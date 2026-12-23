import CoreGraphics
import Darwin
import Foundation

/// Identifies a window beyond its reusable WindowServer number. PID reuse alone must never
/// make this process restore state onto a different app instance.
struct OcclusionWindowIdentity: Hashable, Codable {
    let pid: pid_t
    let processStartSeconds: Int
    let processStartMicroseconds: Int32
    let windowID: CGWindowID

    init(pid: pid_t, processStart: timeval, windowID: CGWindowID) {
        self.pid = pid
        self.processStartSeconds = processStart.tv_sec
        self.processStartMicroseconds = processStart.tv_usec
        self.windowID = windowID
    }
}

struct OcclusionProcessIdentity: Equatable, Codable {
    let pid: pid_t
    let processStartSeconds: Int
    let processStartMicroseconds: Int32
}

enum OcclusionIdentityStatus: Equatable {
    case live
    case confirmedGone
    case unknown
}

enum OcclusionWindowMetadataPolicy {
    static func status(for identity: OcclusionWindowIdentity,
                       rows: [[String: Any]]?) -> OcclusionIdentityStatus {
        guard let rows, !rows.isEmpty else { return .unknown }
        for row in rows {
            guard let number = row[kCGWindowNumber as String] as? NSNumber,
                  number.uint32Value == identity.windowID else { continue }
            guard let owner = row[kCGWindowOwnerPID as String] as? NSNumber else { return .unknown }
            return owner.int32Value == identity.pid ? .live : .confirmedGone
        }
        return .unknown
    }
}

struct OcclusionKeepAliveStateRecord: Equatable, Codable {
    let server: OcclusionProcessIdentity
    let target: OcclusionWindowIdentity
    let previousNotificationsEnabled: Bool
}

protocol OcclusionKeepAliveStateStoring {
    func load() throws -> OcclusionKeepAliveStateRecord?
    func save(_ record: OcclusionKeepAliveStateRecord) throws
    func clear() throws
}

final class FileOcclusionKeepAliveStateStore: OcclusionKeepAliveStateStoring {
    private let url: URL

    init(url: URL) { self.url = url }

    func load() throws -> OcclusionKeepAliveStateRecord? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let owner = attributes[.ownerAccountID] as? NSNumber, owner.intValue != Int(getuid()) {
            throw WindowOcclusionPrivateAPIError.unavailable("The keep-alive recovery file belongs to another user.")
        }
        guard let size = attributes[.size] as? NSNumber, size.intValue <= 4096 else {
            throw WindowOcclusionPrivateAPIError.unavailable("The keep-alive recovery file is oversized.")
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(OcclusionKeepAliveStateRecord.self, from: data)
    }

    func save(_ record: OcclusionKeepAliveStateRecord) throws {
        let data = try JSONEncoder().encode(record)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func clear() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

struct WindowOcclusionCapability: Equatable {
    let missingSymbols: [String]

    var isAvailable: Bool { missingSymbols.isEmpty }

    var unavailableReason: String {
        isAvailable ? "available" : "missing private occlusion symbols: \(missingSymbols.joined(separator: ", "))"
    }
}

protocol WindowOcclusionControlling: AnyObject {
    var occlusionCapability: WindowOcclusionCapability { get }

    /// Changes the notification setting for one window and returns its previous value.
    @discardableResult
    func setWindowOcclusionNotificationsEnabled(_ enabled: Bool, windowID: CGWindowID) throws -> Bool
}

enum WindowOcclusionKeepAliveOutcome: Equatable {
    case enabled
    case alreadyEnabled
    case refused(String)
    case unavailable(String)
    case failed(String)

    var status: String {
        switch self {
        case .enabled: return "enabled"
        case .alreadyEnabled: return "already_enabled"
        case .refused: return "not_armed"
        case .unavailable: return "unavailable"
        case .failed: return "failed"
        }
    }

    var reason: String? {
        switch self {
        case .enabled, .alreadyEnabled: return nil
        case .refused(let reason), .unavailable(let reason), .failed(let reason): return reason
        }
    }

    var json: [String: Any] {
        ["status": status, "reason": reason as Any? ?? NSNull()]
    }
}

/// Runtime-only bridge for the optional WindowServer occlusion notification switch.
/// The symbol and C signature were checked against open-computer-use v1.1.7 (MIT); this file
/// declares the local ABI and lifecycle independently. Missing symbols disable only this feature.
final class SkyLightWindowOcclusionController: WindowOcclusionControlling {
    static let shared = SkyLightWindowOcclusionController()

    private static let frameworkPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let mainConnectionSymbol = "SLSMainConnectionID"
    private static let setNotificationsSymbol = "SLSPackagesEnableWindowOcclusionNotifications"

    private typealias MainConnectionFunction = @convention(c) () -> UInt32
    private typealias SetNotificationsFunction = @convention(c)
        (UInt32, CGWindowID, UInt8, UnsafeMutablePointer<UInt8>?) -> Int32

    private let frameworkHandle: UnsafeMutableRawPointer?
    private let mainConnection: MainConnectionFunction?
    private let setNotifications: SetNotificationsFunction?

    var occlusionCapability: WindowOcclusionCapability {
        var missing: [String] = []
        if mainConnection == nil { missing.append(Self.mainConnectionSymbol) }
        if setNotifications == nil { missing.append(Self.setNotificationsSymbol) }
        return WindowOcclusionCapability(missingSymbols: missing)
    }

    private init() {
        let handle = dlopen(Self.frameworkPath, RTLD_LAZY | RTLD_LOCAL)
        frameworkHandle = handle
        mainConnection = Self.resolve(handle: handle, symbol: Self.mainConnectionSymbol)
        setNotifications = Self.resolve(handle: handle, symbol: Self.setNotificationsSymbol)
    }

    @discardableResult
    func setWindowOcclusionNotificationsEnabled(_ enabled: Bool, windowID: CGWindowID) throws -> Bool {
        guard let mainConnection, let setNotifications else {
            throw WindowOcclusionPrivateAPIError.unavailable(occlusionCapability.unavailableReason)
        }
        var previous: UInt8 = 0
        let status = setNotifications(mainConnection(), windowID, enabled ? 1 : 0, &previous)
        guard status == 0 else { throw WindowOcclusionPrivateAPIError.status(status) }
        return previous != 0
    }

    private static func resolve<T>(handle: UnsafeMutableRawPointer?, symbol: String) -> T? {
        guard let handle, let address = dlsym(handle, symbol) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }
}

private enum WindowOcclusionPrivateAPIError: Error, LocalizedError {
    case unavailable(String)
    case status(Int32)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .status(let status): return "SLSPackagesEnableWindowOcclusionNotifications failed (status \(status))."
        }
    }
}

/// Returns true only when a positive-area part of the target is provably outside every
/// earlier window's rectangular bounds. Unknown covering geometry fails closed.
enum WindowOcclusionVisibility {
    static func hasUncoveredArea(target: CGRect, coveringBounds: [CGRect?]) -> Bool {
        !uncoveredAreas(target: target, coveringBounds: coveringBounds).isEmpty
    }

    /// Empty when the target is covered or any geometry is unknown.
    static func uncoveredAreas(target: CGRect, coveringBounds: [CGRect?]) -> [CGRect] {
        guard isValid(target) else { return [] }
        var uncovered = [target]
        for optionalCover in coveringBounds {
            guard let cover = optionalCover, isValid(cover) else { return [] }
            uncovered = uncovered.flatMap { subtract(cover, from: $0) }
            if uncovered.isEmpty { return [] }
        }
        return uncovered
    }

    private static func subtract(_ cover: CGRect, from bounds: CGRect) -> [CGRect] {
        let intersection = bounds.intersection(cover)
        guard isValid(intersection) else { return [bounds] }

        var pieces: [CGRect] = []
        append(x: bounds.minX, y: bounds.minY, width: bounds.width,
               height: intersection.minY - bounds.minY, to: &pieces)
        append(x: bounds.minX, y: intersection.maxY, width: bounds.width,
               height: bounds.maxY - intersection.maxY, to: &pieces)
        append(x: bounds.minX, y: intersection.minY,
               width: intersection.minX - bounds.minX, height: intersection.height, to: &pieces)
        append(x: intersection.maxX, y: intersection.minY,
               width: bounds.maxX - intersection.maxX, height: intersection.height, to: &pieces)
        return pieces
    }

    private static func append(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                               to pieces: inout [CGRect]) {
        guard width > 0, height > 0 else { return }
        pieces.append(CGRect(x: x, y: y, width: width, height: height))
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite
            && [rect.minX, rect.minY, rect.width, rect.height, rect.maxX, rect.maxY].allSatisfy(\.isFinite)
            && rect.width > 0 && rect.height > 0
    }
}

/// Owns the original WindowServer setting for each process/window identity and restores it
/// after the last local session releases that window. Failed restores stay queued for retry.
final class WindowOcclusionKeepAlive: @unchecked Sendable {
    static let shared = WindowOcclusionKeepAlive(
        controller: SkyLightWindowOcclusionController.shared,
        targetStatus: WindowOcclusionKeepAlive.windowIdentityStatus,
        watchesWindowLifetime: true,
        sessionLock: SharedLock("occlusion-keepalive"),
        stateStore: FileOcclusionKeepAliveStateStore(
            url: SharedLock.sharedFileURL("mac-control-occlusion-keepalive-state.json"))
    )

    private struct Entry {
        let previousNotificationsEnabled: Bool
        var owners: Set<UUID>
    }

    private let lock = NSLock()
    private let controller: WindowOcclusionControlling
    private let targetStatus: (OcclusionWindowIdentity) -> OcclusionIdentityStatus
    private let watchesWindowLifetime: Bool
    private let sessionLock: SharedLock?
    private let stateStore: OcclusionKeepAliveStateStoring?
    private let currentProcessIdentity: () -> OcclusionProcessIdentity?
    private let processIdentityStatus: (OcclusionProcessIdentity) -> OcclusionIdentityStatus
    private var entries: [OcclusionWindowIdentity: Entry] = [:]
    private var targetByOwner: [UUID: OcclusionWindowIdentity] = [:]
    private var exitHookInstalled = false
    private var lifetimeWatch: DispatchSourceTimer?
    private var journalCleanupPending = false
    private var journalRecoveryBlocked = false
    private var journalStateResolvedAwaitingClear = false

    init(controller: WindowOcclusionControlling,
         targetStatus: @escaping (OcclusionWindowIdentity) -> OcclusionIdentityStatus,
         watchesWindowLifetime: Bool = false,
         sessionLock: SharedLock? = nil,
         stateStore: OcclusionKeepAliveStateStoring? = nil,
         currentProcessIdentity: (() -> OcclusionProcessIdentity?)? = nil,
         processIdentityStatus: ((OcclusionProcessIdentity) -> OcclusionIdentityStatus)? = nil) {
        self.controller = controller
        self.targetStatus = targetStatus
        self.watchesWindowLifetime = watchesWindowLifetime
        self.sessionLock = sessionLock
        self.stateStore = stateStore
        self.currentProcessIdentity = currentProcessIdentity ?? Self.liveCurrentProcessIdentity
        self.processIdentityStatus = processIdentityStatus ?? Self.liveProcessIdentityStatus
    }

    deinit {
        lifetimeWatch?.cancel()
    }

    @discardableResult
    func register(owner: UUID, target: OcclusionWindowIdentity,
                  initialVisibilityProven: Bool) -> WindowOcclusionKeepAliveOutcome {
        lock.lock()
        defer { lock.unlock() }

        if entries.isEmpty, journalCleanupPending {
            if let recoveryFailure = recoverJournalLocked(releaseOwnershipWhenResolved: false) {
                return recoveryFailure
            }
        }

        if let priorTarget = targetByOwner[owner] {
            if priorTarget == target, entries[priorTarget]?.owners.contains(owner) == true {
                return .alreadyEnabled
            }
            if !releaseLocked(owner: owner) {
                return .failed("The prior window's occlusion setting could not be restored; no new window was registered.")
            }
        }

        if var existing = entries[target] {
            guard !existing.owners.isEmpty else {
                return .failed("The prior window's occlusion cleanup is still pending; no new owner was registered.")
            }
            existing.owners.insert(owner)
            entries[target] = existing
            targetByOwner[owner] = target
            return .alreadyEnabled
        }
        guard entries.isEmpty else {
            return .refused("This MCP session already owns a different window's occlusion state.")
        }
        guard controller.occlusionCapability.isAvailable else {
            return .unavailable(controller.occlusionCapability.unavailableReason)
        }
        guard targetStatus(target) == .live else {
            return .refused("The selected process or window identity changed before registration.")
        }
        if let ownershipFailure = acquireSessionOwnershipIfNeeded() { return ownershipFailure }
        guard initialVisibilityProven else {
            releaseGlobalOwnershipIfIdle()
            return .refused("The window was already occluded or its visible area could not be proven before registration.")
        }
        guard let serverIdentity = currentProcessIdentity() else {
            releaseGlobalOwnershipIfIdle()
            return .failed("The current helper process identity could not be verified; no occlusion state was changed.")
        }

        do {
            let previous = try controller.setWindowOcclusionNotificationsEnabled(false, windowID: target.windowID)
            let entry = Entry(previousNotificationsEnabled: previous, owners: [owner])
            entries[target] = entry
            targetByOwner[owner] = target
            if let stateStore {
                do {
                    try stateStore.save(OcclusionKeepAliveStateRecord(
                        server: serverIdentity, target: target,
                        previousNotificationsEnabled: previous))
                } catch {
                    targetByOwner.removeValue(forKey: owner)
                    do {
                        try controller.setWindowOcclusionNotificationsEnabled(previous, windowID: target.windowID)
                        entries.removeValue(forKey: target)
                        do {
                            try stateStore.clear()
                            releaseGlobalOwnershipIfIdle()
                            return .failed("The recovery state could not be saved; the original setting was restored. \(error.localizedDescription)")
                        } catch {
                            journalCleanupPending = true
                            journalStateResolvedAwaitingClear = true
                            startLifetimeWatchIfNeeded()
                            return .failed("The original setting was restored, but its recovery file could not be cleared. \(error.localizedDescription)")
                        }
                    } catch let restoreError {
                        entries[target] = Entry(previousNotificationsEnabled: previous, owners: [])
                        journalCleanupPending = true
                        journalStateResolvedAwaitingClear = false
                        installExitHookIfNeeded()
                        startLifetimeWatchIfNeeded()
                        return .failed("The recovery state could not be saved and restoring the original setting failed; cleanup remains pending. \(restoreError.localizedDescription)")
                    }
                }
            }
            installExitHookIfNeeded()
            startLifetimeWatchIfNeeded()
            return .enabled
        } catch {
            releaseGlobalOwnershipIfIdle()
            return .failed(error.localizedDescription)
        }
    }

    /// Returns false when restoring the original value failed and remains pending.
    @discardableResult
    func release(owner: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return releaseLocked(owner: owner)
    }

    /// Retries restoration for every state still owned by this process.
    func releaseAll() {
        lock.lock()
        defer { lock.unlock() }
        for owner in Array(targetByOwner.keys) { _ = releaseLocked(owner: owner) }
        for target in Array(entries.keys) where entries[target]?.owners.isEmpty == true {
            _ = restoreAndRemove(target: target)
        }
        _ = releaseGlobalOwnershipIfIdle()
        stopLifetimeWatchIfIdle()
    }

    /// Attempts journal recovery as soon as the helper starts, without requiring a screenshot.
    /// Unknown process or window metadata retains the recovery record and the cross-process lock.
    @discardableResult
    func recoverAbandonedState() -> WindowOcclusionKeepAliveOutcome? {
        lock.lock()
        defer { lock.unlock() }
        guard entries.isEmpty else { return nil }
        let outcome = recoverJournalLocked(releaseOwnershipWhenResolved: true)
        stopLifetimeWatchIfIdle()
        return outcome
    }

    /// Used to defer a hot process replacement until the window state has been restored.
    var hasManagedState: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !entries.isEmpty || journalCleanupPending
    }

    func isRegistered(owner: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return targetByOwner[owner] != nil
    }

    func isRegistered(owner: UUID, target: OcclusionWindowIdentity) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return targetByOwner[owner] == target
    }

    private func releaseLocked(owner: UUID) -> Bool {
        guard let target = targetByOwner[owner], var entry = entries[target] else {
            targetByOwner.removeValue(forKey: owner)
            return true
        }
        if entry.owners.count > 1 {
            entry.owners.remove(owner)
            entries[target] = entry
            targetByOwner.removeValue(forKey: owner)
            return true
        }
        entry.owners.remove(owner)
        entries[target] = entry
        let restored = restoreAndRemove(target: target)
        if restored { targetByOwner.removeValue(forKey: owner) }
        return restored
    }

    private func restoreAndRemove(target: OcclusionWindowIdentity) -> Bool {
        guard let entry = entries[target] else { return true }
        // A vanished process/window cannot inherit the state. Avoid sending a stale window ID to a
        // newly reused WindowServer object; its original state died with the old window.
        switch targetStatus(target) {
        case .confirmedGone:
            entries.removeValue(forKey: target)
            removeOwnerMappings(for: target)
            return releaseGlobalOwnershipIfIdle()
        case .unknown:
            return false
        case .live:
            break
        }
        do {
            try controller.setWindowOcclusionNotificationsEnabled(
                entry.previousNotificationsEnabled, windowID: target.windowID)
            entries.removeValue(forKey: target)
            removeOwnerMappings(for: target)
            return releaseGlobalOwnershipIfIdle()
        } catch {
            entries[target] = entry
            return false
        }
    }

    func pruneClosedWindows() {
        lock.lock()
        defer { lock.unlock() }
        if entries.isEmpty, journalCleanupPending {
            _ = recoverJournalLocked(releaseOwnershipWhenResolved: true)
        }
        for target in Array(entries.keys) {
            guard targetStatus(target) == .confirmedGone else { continue }
            if entries.removeValue(forKey: target) != nil {
                removeOwnerMappings(for: target)
            }
        }
        for target in Array(entries.keys) where entries[target]?.owners.isEmpty == true {
            _ = restoreAndRemove(target: target)
        }
        _ = releaseGlobalOwnershipIfIdle()
        stopLifetimeWatchIfIdle()
    }

    private func startLifetimeWatchIfNeeded() {
        guard watchesWindowLifetime, lifetimeWatch == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.pruneClosedWindows() }
        lifetimeWatch = timer
        timer.resume()
    }

    private func stopLifetimeWatchIfIdle() {
        guard entries.isEmpty, !journalCleanupPending, let timer = lifetimeWatch else { return }
        timer.setEventHandler {}
        timer.cancel()
        lifetimeWatch = nil
    }

    private func acquireSessionOwnershipIfNeeded() -> WindowOcclusionKeepAliveOutcome? {
        guard (sessionLock == nil) == (stateStore == nil) else {
            return .failed("The cross-process keep-alive lock and recovery store are not configured together.")
        }
        guard let sessionLock, stateStore != nil else { return nil }
        if !sessionLock.isHeld {
            do {
                guard try sessionLock.tryLock() else {
                    return deferRecoveryUntilLockIsAvailable()
                }
            } catch {
                return deferRecoveryAfterLockError(error)
            }
        }
        return recoverJournalLocked(releaseOwnershipWhenResolved: false)
    }

    /// Caller holds `lock`. A successful recovery either leaves the lock held for a new
    /// registration or releases it for startup-only cleanup, as requested by the caller.
    private func recoverJournalLocked(releaseOwnershipWhenResolved: Bool) -> WindowOcclusionKeepAliveOutcome? {
        guard (sessionLock == nil) == (stateStore == nil) else {
            return .failed("The cross-process keep-alive lock and recovery store are not configured together.")
        }
        guard let sessionLock, let stateStore else {
            journalCleanupPending = false
            journalRecoveryBlocked = false
            journalStateResolvedAwaitingClear = false
            return nil
        }
        if journalStateResolvedAwaitingClear {
            return clearResolvedJournalLocked(stateStore: stateStore,
                                              sessionLock: sessionLock,
                                              releaseOwnershipWhenResolved: releaseOwnershipWhenResolved)
        }
        if !sessionLock.isHeld {
            do {
                guard try sessionLock.tryLock() else {
                    return deferRecoveryUntilLockIsAvailable()
                }
            } catch {
                return deferRecoveryAfterLockError(error)
            }
        }

        var priorStateResolved = false
        do {
            guard let previous = try stateStore.load() else {
                journalCleanupPending = false
                journalRecoveryBlocked = false
                journalStateResolvedAwaitingClear = false
                if releaseOwnershipWhenResolved { sessionLock.unlock() }
                return nil
            }

            switch processIdentityStatus(previous.server) {
            case .live:
                // Do not hold the lock while the recorded helper is live. Keep retrying so this
                // helper can recover after that process exits without blocking its current owner.
                journalCleanupPending = true
                journalRecoveryBlocked = false
                journalStateResolvedAwaitingClear = false
                sessionLock.unlock()
                startLifetimeWatchIfNeeded()
                return .unavailable("A live helper still owns a recovery record; no second process changed the window.")
            case .unknown:
                return retainPendingRecovery("The previous helper identity could not be verified; its recovery record and lock were retained.")
            case .confirmedGone:
                break
            }

            switch targetStatus(previous.target) {
            case .unknown:
                return retainPendingRecovery("The target window identity could not be verified; its recovery record and lock were retained.")
            case .confirmedGone:
                priorStateResolved = true
            case .live:
                try controller.setWindowOcclusionNotificationsEnabled(
                    previous.previousNotificationsEnabled, windowID: previous.target.windowID)
                priorStateResolved = true
            }

            journalStateResolvedAwaitingClear = priorStateResolved
            try stateStore.clear()
            journalCleanupPending = false
            journalRecoveryBlocked = false
            journalStateResolvedAwaitingClear = false
            if releaseOwnershipWhenResolved { sessionLock.unlock() }
            return nil
        } catch {
            if priorStateResolved {
                return retainResolvedJournalClearFailure(error)
            }
            return retainPendingRecovery("A previous helper's window state could not be safely restored; its recovery record and lock were retained. \(error.localizedDescription)")
        }
    }

    private func retainPendingRecovery(_ reason: String) -> WindowOcclusionKeepAliveOutcome {
        journalCleanupPending = true
        journalRecoveryBlocked = true
        journalStateResolvedAwaitingClear = false
        startLifetimeWatchIfNeeded()
        return .unavailable(reason)
    }

    private func clearResolvedJournalLocked(stateStore: OcclusionKeepAliveStateStoring,
                                            sessionLock: SharedLock,
                                            releaseOwnershipWhenResolved: Bool) -> WindowOcclusionKeepAliveOutcome? {
        if !sessionLock.isHeld {
            do {
                guard try sessionLock.tryLock() else {
                    return deferRecoveryUntilLockIsAvailable()
                }
            } catch {
                return deferRecoveryAfterLockError(error)
            }
        }
        do {
            try stateStore.clear()
            journalCleanupPending = false
            journalRecoveryBlocked = false
            journalStateResolvedAwaitingClear = false
            if releaseOwnershipWhenResolved { sessionLock.unlock() }
            return nil
        } catch {
            journalCleanupPending = true
            journalRecoveryBlocked = false
            journalStateResolvedAwaitingClear = true
            startLifetimeWatchIfNeeded()
            return .failed("The window state was restored, but its recovery record could not be cleared. \(error.localizedDescription)")
        }
    }

    private func deferRecoveryUntilLockIsAvailable() -> WindowOcclusionKeepAliveOutcome {
        journalCleanupPending = true
        journalRecoveryBlocked = false
        startLifetimeWatchIfNeeded()
        return .unavailable("Another mac-control process owns the keep-alive lock; recovery will retry without blocking it.")
    }

    private func deferRecoveryAfterLockError(_ error: Error) -> WindowOcclusionKeepAliveOutcome {
        journalCleanupPending = true
        journalRecoveryBlocked = false
        startLifetimeWatchIfNeeded()
        return .unavailable("The keep-alive lock could not be acquired; recovery will retry without blocking. \(error.localizedDescription)")
    }

    private func retainResolvedJournalClearFailure(_ error: Error) -> WindowOcclusionKeepAliveOutcome {
        journalCleanupPending = true
        journalRecoveryBlocked = false
        journalStateResolvedAwaitingClear = true
        startLifetimeWatchIfNeeded()
        return .failed("The window state was restored, but its recovery record could not be cleared. \(error.localizedDescription)")
    }

    private func removeOwnerMappings(for target: OcclusionWindowIdentity) {
        let owners = targetByOwner.compactMap { owner, mappedTarget in
            mappedTarget == target ? owner : nil
        }
        for owner in owners { targetByOwner.removeValue(forKey: owner) }
    }

    /// Clears the shared recovery record before releasing the OS lock. If the file cannot be
    /// cleared, keep the lock so another helper cannot mistake this state for an abandoned owner.
    @discardableResult
    private func releaseGlobalOwnershipIfIdle() -> Bool {
        guard entries.isEmpty else { return true }
        guard !journalRecoveryBlocked else { return false }
        if let sessionLock, !sessionLock.isHeld { return true }
        if let stateStore {
            do {
                try stateStore.clear()
                journalCleanupPending = false
                journalRecoveryBlocked = false
                journalStateResolvedAwaitingClear = false
            } catch {
                journalCleanupPending = true
                journalStateResolvedAwaitingClear = true
                return false
            }
        }
        sessionLock?.unlock()
        return true
    }

    private func installExitHookIfNeeded() {
        guard !exitHookInstalled else { return }
        exitHookInstalled = true
        atexit {
            WindowOcclusionKeepAlive.shared.releaseAll()
        }
    }

    private static func windowIdentityStatus(_ identity: OcclusionWindowIdentity) -> OcclusionIdentityStatus {
        switch processStatus(pid: identity.pid) {
        case .unknown:
            return .unknown
        case .confirmedGone:
            return .confirmedGone
        case .live(let process):
            guard process.processStartSeconds == identity.processStartSeconds,
                  process.processStartMicroseconds == identity.processStartMicroseconds else {
                return .confirmedGone
            }
            let rows = CGWindowListCopyWindowInfo([.optionIncludingWindow], identity.windowID) as? [[String: Any]]
            return OcclusionWindowMetadataPolicy.status(for: identity, rows: rows)
        }
    }

    private static func liveCurrentProcessIdentity() -> OcclusionProcessIdentity? {
        guard case .live(let identity) = processStatus(pid: getpid()) else { return nil }
        return identity
    }

    private static func liveProcessIdentityStatus(_ identity: OcclusionProcessIdentity) -> OcclusionIdentityStatus {
        switch processStatus(pid: identity.pid) {
        case .unknown: return .unknown
        case .confirmedGone: return .confirmedGone
        case .live(let current): return current == identity ? .live : .confirmedGone
        }
    }

    private enum ProcessStatus {
        case live(OcclusionProcessIdentity)
        case confirmedGone
        case unknown
    }

    private static func processStatus(pid: pid_t) -> ProcessStatus {
        var process = proc_bsdinfo()
        let processSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, processSize) == processSize {
            guard process.pbi_pid == UInt32(pid) else { return .confirmedGone }
            return .live(OcclusionProcessIdentity(pid: pid,
                                                  processStartSeconds: Int(process.pbi_start_tvsec),
                                                  processStartMicroseconds: Int32(process.pbi_start_tvusec)))
        }
        if kill(pid, 0) == -1, errno == ESRCH { return .confirmedGone }
        return .unknown
    }
}
