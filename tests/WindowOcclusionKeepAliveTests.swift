import CoreGraphics
import Foundation

private final class MockOcclusionController: WindowOcclusionControlling {
    var occlusionCapability = WindowOcclusionCapability(missingSymbols: [])
    var enabledByWindow: [CGWindowID: Bool] = [:]
    var calls: [(enabled: Bool, windowID: CGWindowID)] = []
    var failNextRestore = false

    func setWindowOcclusionNotificationsEnabled(_ enabled: Bool, windowID: CGWindowID) throws -> Bool {
        calls.append((enabled, windowID))
        if enabled, failNextRestore {
            failNextRestore = false
            throw TestError.restoreFailed
        }
        let previous = enabledByWindow[windowID] ?? true
        enabledByWindow[windowID] = enabled
        return previous
    }

    private enum TestError: Error { case restoreFailed }
}

private final class MockOcclusionStateStore: OcclusionKeepAliveStateStoring {
    var record: OcclusionKeepAliveStateRecord?
    var failNextClear = false
    var failNextSaveAfterWriting = false

    func load() throws -> OcclusionKeepAliveStateRecord? { record }
    func save(_ record: OcclusionKeepAliveStateRecord) throws {
        self.record = record
        if failNextSaveAfterWriting {
            failNextSaveAfterWriting = false
            throw TestError.saveFailedAfterWriting
        }
    }
    func clear() throws {
        if failNextClear {
            failNextClear = false
            throw TestError.clearFailed
        }
        record = nil
    }

    private enum TestError: Error { case clearFailed, saveFailedAfterWriting }
}

@main
struct WindowOcclusionKeepAliveTests {
    static func main() {
        testVisibilityProof()
        testVisibleWindowRegistrationRestoresOriginalState()
        testAlreadyDisabledStateRemainsDisabled()
        testOccludedAndUnavailableFallbacksDoNotCallPrivateAPI()
        testOwnerChangeRestoresOldWindowBeforeRegisteringNewIdentity()
        testSharedRegistrationRestoresAfterLastOwner()
        testGlobalLockPreventsOverlappingHelpers()
        testJournalClearFailureKeepsTheGlobalLock()
        testLocalRestoreRetriesOnlyJournalClearAfterTransientFailure()
        testAbandonedRestoreRetriesOnlyJournalClearAfterTransientFailure()
        testStaleOwnerRestoresBeforeNewRegistration()
        testUnknownReleasePreservesEntryJournalAndLock()
        testSameOwnerCannotReRegisterPendingCleanup()
        testUnknownPrunePreservesEntryAndAllowsLaterRetry()
        testStartupRecoveryRetriesUnknownMetadataWithoutScreenshot()
        testLivePreviousServerDoesNotBlockOrLoseJournal()
        testBusyStartupLockRetriesAfterPreviousHelperExits()
        testStartupLockOpenErrorSchedulesRetry()
        testResolvedClearLockOpenErrorSchedulesRetry()
        testWindowListMetadataPolicyFailsClosed()
        testDifferentOwnerCannotJoinOwnerlessCleanup()
        testJournalPendingLocalEntryBypassesAbandonedRecovery()
        testFileJournalRoundTripsAndClears()
        testFailedRestoreRemainsRetryable()
        testClosedWindowIsNotRestoredThroughAReusedID()
        print("Window occlusion keep-alive tests passed")
    }

    private static func testVisibilityProof() {
        let target = CGRect(x: 0, y: 0, width: 100, height: 80)
        require(WindowOcclusionVisibility.hasUncoveredArea(target: target, coveringBounds: []),
                "an initially visible window should qualify")
        require(!WindowOcclusionVisibility.hasUncoveredArea(
            target: target, coveringBounds: [CGRect(x: -10, y: -10, width: 120, height: 100)]),
                "one covering window should refuse a fully occluded target")
        require(WindowOcclusionVisibility.hasUncoveredArea(
            target: target, coveringBounds: [CGRect(x: 0, y: 0, width: 80, height: 80)]),
                "a positive-area visible part should qualify")
        require(!WindowOcclusionVisibility.hasUncoveredArea(
            target: target,
            coveringBounds: [CGRect(x: 0, y: 0, width: 50, height: 80),
                             CGRect(x: 50, y: 0, width: 50, height: 80)]),
                "the union of covering windows should refuse a fully occluded target")
        require(WindowOcclusionVisibility.uncoveredAreas(
            target: target, coveringBounds: [CGRect(x: 0, y: 0, width: 80, height: 80)])
                == [CGRect(x: 80, y: 0, width: 20, height: 80)],
                "the visible part should be returned for a further check")
        require(!WindowOcclusionVisibility.hasUncoveredArea(target: target, coveringBounds: [nil]),
                "unknown covering geometry must fail closed")
        require(!WindowOcclusionVisibility.hasUncoveredArea(
            target: CGRect(x: CGFloat.nan, y: 0, width: 100, height: 80), coveringBounds: []),
                "invalid target geometry must fail closed")
    }

    private static func testVisibleWindowRegistrationRestoresOriginalState() {
        let controller = MockOcclusionController()
        let manager = makeManager(controller)
        let owner = UUID()
        let target = identity(pid: 40, start: 100, windowID: 7)

        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "a visible target should be registered")
        require(controller.enabledByWindow[7] == false && manager.isRegistered(owner: owner),
                "registration should disable notifications for the exact window")
        require(manager.register(owner: owner, target: target, initialVisibilityProven: false) == .alreadyEnabled,
                "the same owner and identity should be idempotent even after the window is covered")
        require(controller.calls.count == 1, "idempotent registration must not overwrite the saved prior state")
        require(manager.release(owner: owner), "the prior setting should restore")
        require(controller.enabledByWindow[7] == true && !manager.hasManagedState,
                "release should restore the exact original enabled value")
    }

    private static func testAlreadyDisabledStateRemainsDisabled() {
        let controller = MockOcclusionController()
        controller.enabledByWindow[8] = false
        let manager = makeManager(controller)
        let owner = UUID()
        let target = identity(pid: 41, start: 101, windowID: 8)

        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "an originally disabled setting can be scoped to a session")
        require(manager.release(owner: owner), "originally disabled state should restore")
        require(controller.enabledByWindow[8] == false,
                "cleanup must not enable notifications another owner had already disabled")
        require(controller.calls.map(\.enabled) == [false, false],
                "restore should use the captured prior value, including false")
    }

    private static func testOccludedAndUnavailableFallbacksDoNotCallPrivateAPI() {
        let controller = MockOcclusionController()
        let manager = makeManager(controller)
        let target = identity(pid: 42, start: 102, windowID: 9)
        let occluded = manager.register(owner: UUID(), target: target, initialVisibilityProven: false)
        require(occluded.status == "not_armed" && controller.calls.isEmpty,
                "an initially covered target should leave the normal capture path alone")

        controller.occlusionCapability = WindowOcclusionCapability(missingSymbols: ["SLSPackagesEnableWindowOcclusionNotifications"])
        let unavailable = manager.register(owner: UUID(), target: target, initialVisibilityProven: true)
        require(unavailable.status == "unavailable" && unavailable.reason?.contains("SLSPackagesEnableWindowOcclusionNotifications") == true,
                "a missing private symbol should report the runtime fallback reason")
        require(controller.calls.isEmpty && !manager.hasManagedState,
                "the unavailable fallback must not mutate WindowServer state")
    }

    private static func testOwnerChangeRestoresOldWindowBeforeRegisteringNewIdentity() {
        let controller = MockOcclusionController()
        let manager = makeManager(controller)
        let owner = UUID()
        let original = identity(pid: 43, start: 103, windowID: 10)
        let relaunched = identity(pid: 43, start: 104, windowID: 10)

        require(manager.register(owner: owner, target: original, initialVisibilityProven: true) == .enabled,
                "the first process identity should register")
        require(manager.register(owner: owner, target: relaunched, initialVisibilityProven: true) == .enabled,
                "a different process start must be treated as a new target")
        require(controller.calls.map(\.enabled) == [false, true, false],
                "the old process setting must restore before the new identity is changed")
        require(controller.enabledByWindow[10] == false,
                "the new process should now own the disabled setting")
        require(manager.release(owner: owner) && controller.enabledByWindow[10] == true,
                "the new process identity should restore on release")
    }

    private static func testSharedRegistrationRestoresAfterLastOwner() {
        let controller = MockOcclusionController()
        let manager = makeManager(controller)
        let first = UUID()
        let second = UUID()
        let target = identity(pid: 44, start: 105, windowID: 11)

        require(manager.register(owner: first, target: target, initialVisibilityProven: true) == .enabled,
                "first owner should register")
        require(manager.register(owner: second, target: target, initialVisibilityProven: false) == .alreadyEnabled,
                "a second local owner can share the already pinned target")
        require(manager.release(owner: first) && controller.calls.count == 1,
                "releasing one owner must not restore while another still holds the target")
        require(manager.release(owner: second) && controller.enabledByWindow[11] == true,
                "the final owner should restore the original state")
    }

    private static func testGlobalLockPreventsOverlappingHelpers() {
        let controllerA = MockOcclusionController()
        let controllerB = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-test-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let processA = OcclusionProcessIdentity(pid: 60, processStartSeconds: 120, processStartMicroseconds: 1)
        let processB = OcclusionProcessIdentity(pid: 61, processStartSeconds: 121, processStartMicroseconds: 2)
        let first = WindowOcclusionKeepAlive(
            controller: controllerA, targetStatus: { _ in .live },
            sessionLock: SharedLock(lockName), stateStore: stateStore,
            currentProcessIdentity: { processA }, processIdentityStatus: { _ in .confirmedGone })
        let second = WindowOcclusionKeepAlive(
            controller: controllerB, targetStatus: { _ in .live },
            sessionLock: SharedLock(lockName), stateStore: stateStore,
            currentProcessIdentity: { processB }, processIdentityStatus: { _ in .confirmedGone })
        let ownerA = UUID()
        let ownerB = UUID()
        let target = identity(pid: 62, start: 122, windowID: 14)

        require(first.register(owner: ownerA, target: target, initialVisibilityProven: true) == .enabled,
                "the first helper should acquire the process-shared session lock")
        let blocked = second.register(owner: ownerB, target: target, initialVisibilityProven: true)
        require(blocked.status == "unavailable" && controllerB.calls.isEmpty,
                "a second helper must not read or overwrite the active helper's prior setting")
        require(first.release(owner: ownerA), "the first helper should restore before releasing its lock")
        require(second.register(owner: ownerB, target: target, initialVisibilityProven: true) == .enabled,
                "the second helper can register after the first releases")
        require(second.release(owner: ownerB), "the second helper should restore its own captured prior value")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testStaleOwnerRestoresBeforeNewRegistration() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-recovery-test-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let target = identity(pid: 63, start: 123, windowID: 15)
        controller.enabledByWindow[target.windowID] = false
        stateStore.record = OcclusionKeepAliveStateRecord(
            server: OcclusionProcessIdentity(pid: 64, processStartSeconds: 124, processStartMicroseconds: 3),
            target: target, previousNotificationsEnabled: true)
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in .live },
            sessionLock: SharedLock(lockName), stateStore: stateStore,
            currentProcessIdentity: { OcclusionProcessIdentity(pid: 65, processStartSeconds: 125, processStartMicroseconds: 4) },
            processIdentityStatus: { _ in .confirmedGone })
        let owner = UUID()

        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "a new helper should restore a dead helper's journal before registering")
        require(controller.calls.map(\.enabled) == [true, false] && controller.enabledByWindow[target.windowID] == false,
                "stale recovery should restore the original value before applying the new session's setting")
        require(manager.release(owner: owner) && controller.enabledByWindow[target.windowID] == true,
                "the new helper should later restore the recovered original value")
        require(stateStore.record == nil, "the recovery journal should be removed after restoration")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testJournalClearFailureKeepsTheGlobalLock() {
        let controllerA = MockOcclusionController()
        let controllerB = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-clear-test-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let first = WindowOcclusionKeepAlive(
            controller: controllerA, targetStatus: { _ in .live },
            sessionLock: SharedLock(lockName), stateStore: stateStore)
        let second = WindowOcclusionKeepAlive(
            controller: controllerB, targetStatus: { _ in .live },
            sessionLock: SharedLock(lockName), stateStore: stateStore)
        let ownerA = UUID()
        let ownerB = UUID()
        let target = identity(pid: 66, start: 126, windowID: 16)

        require(first.register(owner: ownerA, target: target, initialVisibilityProven: true) == .enabled,
                "the first helper should register")
        stateStore.failNextClear = true
        require(!first.release(owner: ownerA) && first.hasManagedState,
                "a failed journal clear should retain ownership until a retry")
        require(second.register(owner: ownerB, target: target, initialVisibilityProven: true).status == "unavailable"
                    && controllerB.calls.isEmpty,
                "a second helper must not take over while journal cleanup is pending")
        first.releaseAll()
        require(!first.hasManagedState, "a later cleanup should clear the journal and release the global lock")
        require(second.register(owner: ownerB, target: target, initialVisibilityProven: true) == .enabled,
                "a second helper should proceed after cleanup completes")
        require(second.release(owner: ownerB), "the second helper should restore")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testLocalRestoreRetriesOnlyJournalClearAfterTransientFailure() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-local-clear-retry-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in .live },
            watchesWindowLifetime: true,
            sessionLock: sessionLock, stateStore: stateStore)
        let owner = UUID()
        let target = identity(pid: 85, start: 145, windowID: 25)

        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "the target should register before the journal clear fails")
        stateStore.failNextClear = true
        require(!manager.release(owner: owner) && manager.hasManagedState && sessionLock.isHeld,
                "a transient clear failure should retain local pending cleanup and the lock")
        require(controller.calls.map(\.enabled) == [false, true] && stateStore.record != nil,
                "release should already restore the original setting while retaining its record")

        manager.pruneClosedWindows()
        require(stateStore.record == nil && !sessionLock.isHeld && !manager.hasManagedState,
                "the next cleanup pass should clear the known-restored journal and release the lock")
        require(controller.calls.map(\.enabled) == [false, true],
                "local clear retry must not treat this live server's journal as abandoned or restore again")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testAbandonedRestoreRetriesOnlyJournalClearAfterTransientFailure() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-abandoned-clear-retry-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        let target = identity(pid: 86, start: 146, windowID: 26)
        stateStore.record = OcclusionKeepAliveStateRecord(
            server: processIdentity(pid: 87, start: 147), target: target,
            previousNotificationsEnabled: true)
        controller.enabledByWindow[target.windowID] = false
        stateStore.failNextClear = true
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in .live },
            watchesWindowLifetime: true,
            sessionLock: sessionLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 88, start: 148) },
            processIdentityStatus: { _ in .confirmedGone })

        require(manager.recoverAbandonedState()?.status == "failed",
                "startup should report when the restored journal cannot be cleared")
        require(controller.calls.map(\.enabled) == [true] && stateStore.record != nil && sessionLock.isHeld,
                "the successful restore should retain a clear-only retry under the lock")

        manager.pruneClosedWindows()
        require(controller.calls.map(\.enabled) == [true],
                "retrying the clear must not replay the prior setting over later app state")
        require(stateStore.record == nil && !sessionLock.isHeld && !manager.hasManagedState,
                "the clear-only retry should remove the journal and release ownership")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testFileJournalRoundTripsAndClears() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-control-occlusion-test-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("state.json")
        let store = FileOcclusionKeepAliveStateStore(url: url)
        let record = OcclusionKeepAliveStateRecord(
            server: OcclusionProcessIdentity(pid: 67, processStartSeconds: 127, processStartMicroseconds: 5),
            target: identity(pid: 68, start: 128, windowID: 17),
            previousNotificationsEnabled: false)
        do {
            try store.save(record)
            let savedRecord = try store.load()
            require(savedRecord == record, "the recovery journal should preserve process, window, and prior state")
            try store.clear()
            let clearedRecord = try store.load()
            require(clearedRecord == nil, "clearing should remove the recovery journal")
        } catch {
            fatalError("file-backed journal round-trip failed: \(error)")
        }
        try? FileManager.default.removeItem(at: directory)
    }

    private static func testFailedRestoreRemainsRetryable() {
        let controller = MockOcclusionController()
        let manager = makeManager(controller)
        let owner = UUID()
        let target = identity(pid: 45, start: 106, windowID: 12)
        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "target should register")
        controller.failNextRestore = true
        require(!manager.release(owner: owner) && manager.hasManagedState,
                "failed restoration should remain queued rather than be forgotten")
        manager.releaseAll()
        require(!manager.hasManagedState && controller.enabledByWindow[12] == true,
                "a later cleanup pass should restore and remove the pending entry")
    }

    private static func testClosedWindowIsNotRestoredThroughAReusedID() {
        let controller = MockOcclusionController()
        var targetStatus: OcclusionIdentityStatus = .live
        let manager = WindowOcclusionKeepAlive(controller: controller,
                                              targetStatus: { _ in targetStatus })
        let owner = UUID()
        let target = identity(pid: 46, start: 107, windowID: 13)
        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "target should register")
        targetStatus = .confirmedGone
        manager.pruneClosedWindows()
        require(!manager.isRegistered(owner: owner) && !manager.hasManagedState,
                "the window lifetime cleanup should release a closed identity")
        require(manager.release(owner: owner), "closing the session after pruning should be idempotent")
        require(controller.calls.count == 1,
                "cleanup must not apply stale prior state to a reused WindowServer ID")
    }

    private static func testUnknownReleasePreservesEntryJournalAndLock() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-unknown-release-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        var targetStatus: OcclusionIdentityStatus = .live
        let target = identity(pid: 69, start: 129, windowID: 18)
        let owner = UUID()
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in targetStatus },
            sessionLock: sessionLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 70, start: 130) },
            processIdentityStatus: { _ in .confirmedGone })

        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "the target should register before its status becomes unknown")
        targetStatus = .unknown
        require(!manager.release(owner: owner),
                "release must report pending when liveness metadata is unknown")
        require(manager.isRegistered(owner: owner) && manager.hasManagedState,
                "unknown liveness must leave an ownerless cleanup entry associated with its caller")
        require(stateStore.record?.target == target && sessionLock.isHeld,
                "unknown liveness must preserve the recovery journal and global lock")
        require(controller.calls.map(\.enabled) == [false],
                "unknown liveness must not restore through a possibly reused window ID")

        targetStatus = .live
        manager.pruneClosedWindows()
        require(controller.enabledByWindow[target.windowID] == true && stateStore.record == nil,
                "a later prune should retry the ownerless entry, restore it, and clear its journal")
        require(!manager.isRegistered(owner: owner),
                "successful timer-style cleanup should remove the released owner's association")
        require(!sessionLock.isHeld && !manager.hasManagedState,
                "successful retry should release managed state and the cross-process lock")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testSameOwnerCannotReRegisterPendingCleanup() {
        let controller = MockOcclusionController()
        var targetStatus: OcclusionIdentityStatus = .live
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in targetStatus })
        let owner = UUID()
        let target = identity(pid: 81, start: 141, windowID: 23)

        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "the target should register")
        targetStatus = .unknown
        require(!manager.release(owner: owner), "unknown liveness should leave cleanup pending")
        let blocked = manager.register(owner: owner, target: target, initialVisibilityProven: true)
        require(blocked.status == "failed" && manager.hasManagedState,
                "the same owner must not receive alreadyEnabled while its entry is ownerless cleanup")
        require(controller.calls.map(\.enabled) == [false],
                "blocked re-registration must not alter the pending window state")

        targetStatus = .live
        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "re-registration can proceed after it first restores the pending state")
        require(controller.calls.map(\.enabled) == [false, true, false] && manager.isRegistered(owner: owner),
                "the old state must restore before a new owner registration is armed")
        require(manager.release(owner: owner) && !manager.hasManagedState,
                "the re-registered owner should restore cleanly on release")
    }

    private static func testUnknownPrunePreservesEntryAndAllowsLaterRetry() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-unknown-prune-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        var targetStatus: OcclusionIdentityStatus = .live
        let target = identity(pid: 71, start: 131, windowID: 19)
        let owner = UUID()
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in targetStatus },
            sessionLock: sessionLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 72, start: 132) },
            processIdentityStatus: { _ in .confirmedGone })

        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "the target should register before pruning")
        targetStatus = .unknown
        manager.pruneClosedWindows()
        require(manager.isRegistered(owner: owner) && manager.hasManagedState,
                "pruning must not discard an entry with unknown liveness")
        require(stateStore.record?.target == target && sessionLock.isHeld,
                "pruning must keep its journal and lock while liveness is unknown")
        require(controller.calls.map(\.enabled) == [false],
                "pruning must not restore through a possibly reused window ID")

        targetStatus = .live
        manager.releaseAll()
        require(controller.enabledByWindow[target.windowID] == true && stateStore.record == nil,
                "a later cleanup pass should restore after liveness is verified")
        require(!manager.hasManagedState && !sessionLock.isHeld,
                "successful retry should release the lock")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testStartupRecoveryRetriesUnknownMetadataWithoutScreenshot() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-startup-recovery-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        let target = identity(pid: 73, start: 133, windowID: 20)
        stateStore.record = OcclusionKeepAliveStateRecord(
            server: processIdentity(pid: 74, start: 134), target: target,
            previousNotificationsEnabled: true)
        controller.enabledByWindow[target.windowID] = false
        var serverStatus: OcclusionIdentityStatus = .unknown
        var targetStatus: OcclusionIdentityStatus = .unknown
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in targetStatus },
            sessionLock: sessionLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 75, start: 135) },
            processIdentityStatus: { _ in serverStatus })

        require(manager.recoverAbandonedState()?.status == "unavailable",
                "startup recovery should retain a journal when the old server identity is unknown")
        require(stateStore.record != nil && sessionLock.isHeld && controller.calls.isEmpty,
                "an unqueryable server must not be treated as dead or have its journal changed")
        let blocked = manager.register(owner: UUID(), target: target, initialVisibilityProven: false)
        require(blocked.status == "unavailable" && controller.calls.isEmpty,
                "pending startup recovery must block registration even when a screenshot cannot prove visibility")

        serverStatus = .confirmedGone
        require(manager.recoverAbandonedState()?.status == "unavailable",
                "a confirmed dead helper still needs a verified target before restoration")
        require(stateStore.record != nil && sessionLock.isHeld && controller.calls.isEmpty,
                "unknown target metadata must retain the abandoned journal and lock")

        targetStatus = .live
        require(manager.recoverAbandonedState() == nil,
                "later startup recovery should restore once both identities are verified")
        require(controller.enabledByWindow[target.windowID] == true && stateStore.record == nil,
                "startup recovery should restore and clear the abandoned record without a screenshot")
        require(!sessionLock.isHeld && !manager.hasManagedState,
                "successful startup recovery should release the lock")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testLivePreviousServerDoesNotBlockOrLoseJournal() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-live-server-retry-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        let target = identity(pid: 78, start: 138, windowID: 22)
        stateStore.record = OcclusionKeepAliveStateRecord(
            server: processIdentity(pid: 79, start: 139), target: target,
            previousNotificationsEnabled: true)
        controller.enabledByWindow[target.windowID] = false
        var serverStatus: OcclusionIdentityStatus = .live
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in .live },
            watchesWindowLifetime: true,
            sessionLock: sessionLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 80, start: 140) },
            processIdentityStatus: { _ in serverStatus })

        require(manager.recoverAbandonedState()?.status == "unavailable",
                "a live recorded helper must not be treated as abandoned")
        require(!sessionLock.isHeld && stateStore.record != nil && controller.calls.isEmpty,
                "startup must release its lock without restoring or deleting a live helper's journal")
        require(manager.hasManagedState,
                "the retained journal should keep recovery pending for a later retry")
        let blocked = manager.register(owner: UUID(), target: target, initialVisibilityProven: false)
        require(blocked.status == "unavailable" && !sessionLock.isHeld && controller.calls.isEmpty,
                "registration must remain blocked without holding the live helper's lock")

        serverStatus = .confirmedGone
        manager.pruneClosedWindows()
        require(controller.enabledByWindow[target.windowID] == true && stateStore.record == nil,
                "a timer-style retry should restore after the recorded helper is confirmed gone")
        require(!sessionLock.isHeld && !manager.hasManagedState,
                "completed retry should clear pending state and release the lock")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testBusyStartupLockRetriesAfterPreviousHelperExits() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-busy-startup-lock-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let activeHelperLock = SharedLock(lockName)
        let target = identity(pid: 82, start: 142, windowID: 24)
        stateStore.record = OcclusionKeepAliveStateRecord(
            server: processIdentity(pid: 83, start: 143), target: target,
            previousNotificationsEnabled: true)
        controller.enabledByWindow[target.windowID] = false
        let managerLock = SharedLock(lockName)
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in .live },
            watchesWindowLifetime: true,
            sessionLock: managerLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 84, start: 144) },
            processIdentityStatus: { _ in .confirmedGone })

        let acquiredLock: Bool
        do {
            acquiredLock = try activeHelperLock.tryLock()
        } catch {
            fatalError("could not set up the active helper lock: \(error)")
        }
        require(acquiredLock, "the simulated previous helper should acquire the lock")
        require(manager.recoverAbandonedState()?.status == "unavailable",
                "startup must defer when the previous helper still holds the shared lock")
        require(manager.hasManagedState && !managerLock.isHeld && activeHelperLock.isHeld,
                "deferred recovery must track pending work without holding or disrupting the active lock")
        require(stateStore.record != nil && controller.calls.isEmpty,
                "a busy lock must leave the record and target untouched")

        activeHelperLock.unlock()
        manager.pruneClosedWindows()
        require(controller.enabledByWindow[target.windowID] == true && stateStore.record == nil,
                "the next timer-style retry should recover after the old helper releases or crashes")
        require(!manager.hasManagedState && !managerLock.isHeld,
                "successful retry should clear pending work and release its lock")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testStartupLockOpenErrorSchedulesRetry() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-startup-lock-error-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let target = identity(pid: 89, start: 149, windowID: 27)
        stateStore.record = OcclusionKeepAliveStateRecord(
            server: processIdentity(pid: 90, start: 150), target: target,
            previousNotificationsEnabled: true)
        controller.enabledByWindow[target.windowID] = false
        let sessionLock = SharedLock(lockName)
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in .live },
            watchesWindowLifetime: true,
            sessionLock: sessionLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 91, start: 151) },
            processIdentityStatus: { _ in .confirmedGone })
        do {
            try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: false)
        } catch {
            fatalError("could not create the deterministic lock-open failure: \(error)")
        }

        require(manager.recoverAbandonedState()?.status == "unavailable",
                "a lock-open error should defer recovery instead of ending startup recovery")
        require(manager.hasManagedState && !sessionLock.isHeld && stateStore.record != nil && controller.calls.isEmpty,
                "lock-open failure must preserve pending state without touching the target")

        do {
            try FileManager.default.removeItem(at: lockURL)
        } catch {
            fatalError("could not remove the lock-open blocker: \(error)")
        }
        manager.pruneClosedWindows()
        require(controller.enabledByWindow[target.windowID] == true && stateStore.record == nil,
                "the scheduled retry path should recover once the lock can be opened")
        require(!manager.hasManagedState && !sessionLock.isHeld,
                "successful retry should clear pending state and release the lock")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testResolvedClearLockOpenErrorSchedulesRetry() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-resolved-lock-error-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        let target = identity(pid: 92, start: 152, windowID: 28)
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in .live },
            watchesWindowLifetime: true,
            sessionLock: sessionLock, stateStore: stateStore)
        let owner = UUID()
        require(manager.register(owner: owner, target: target, initialVisibilityProven: true) == .enabled,
                "the target should register before journal cleanup")
        stateStore.failNextClear = true
        require(!manager.release(owner: owner) && manager.hasManagedState,
                "the first clear should fail after successful local restoration")

        sessionLock.unlock()
        do {
            try FileManager.default.removeItem(at: lockURL)
            try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: false)
        } catch {
            fatalError("could not create the deterministic clear-lock failure: \(error)")
        }
        manager.pruneClosedWindows()
        require(manager.hasManagedState && !sessionLock.isHeld && stateStore.record != nil,
                "a clear retry lock-open error should remain pending and preserve the journal")
        require(controller.calls.map(\.enabled) == [false, true],
                "lock-open failure must not replay the completed restoration")

        do {
            try FileManager.default.removeItem(at: lockURL)
        } catch {
            fatalError("could not remove the clear-lock blocker: \(error)")
        }
        manager.pruneClosedWindows()
        require(!manager.hasManagedState && !sessionLock.isHeld && stateStore.record == nil,
                "the later retry should clear the journal after acquiring the lock")
        require(controller.calls.map(\.enabled) == [false, true],
                "successful clear retry must not apply the prior setting a second time")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testWindowListMetadataPolicyFailsClosed() {
        let target = identity(pid: 93, start: 153, windowID: 29)
        require(OcclusionWindowMetadataPolicy.status(for: target, rows: nil) == .unknown,
                "a failed WindowServer query must remain unknown")
        require(OcclusionWindowMetadataPolicy.status(for: target, rows: []) == .unknown,
                "an empty WindowServer result cannot prove the target is gone")
        let unrelatedRow: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: target.windowID + 1),
            kCGWindowOwnerPID as String: NSNumber(value: target.pid)
        ]
        require(OcclusionWindowMetadataPolicy.status(for: target, rows: [unrelatedRow]) == .unknown,
                "a row without the exact window ID cannot prove liveness or death")
        let missingOwnerRow: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: target.windowID)
        ]
        require(OcclusionWindowMetadataPolicy.status(for: target, rows: [missingOwnerRow]) == .unknown,
                "missing owner metadata must not be treated as a reused window")
        let matchingRow: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: target.windowID),
            kCGWindowOwnerPID as String: NSNumber(value: target.pid)
        ]
        require(OcclusionWindowMetadataPolicy.status(for: target, rows: [matchingRow]) == .live,
                "an exact window ID with its original owner confirms liveness")
        let reusedRow: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: target.windowID),
            kCGWindowOwnerPID as String: NSNumber(value: target.pid + 1)
        ]
        require(OcclusionWindowMetadataPolicy.status(for: target, rows: [reusedRow]) == .confirmedGone,
                "an exact window ID with another owner confirms ID reuse")
    }

    private static func testDifferentOwnerCannotJoinOwnerlessCleanup() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-different-owner-pending-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        var targetStatus: OcclusionIdentityStatus = .live
        let target = identity(pid: 94, start: 154, windowID: 30)
        let ownerA = UUID()
        let ownerB = UUID()
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in targetStatus },
            sessionLock: sessionLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 95, start: 155) },
            processIdentityStatus: { _ in .confirmedGone })

        require(manager.register(owner: ownerA, target: target, initialVisibilityProven: true) == .enabled,
                "owner A should register")
        targetStatus = .unknown
        require(!manager.release(owner: ownerA), "owner A release should remain pending while identity is unknown")
        let blocked = manager.register(owner: ownerB, target: target, initialVisibilityProven: true)
        require(blocked.status == "failed" && !manager.isRegistered(owner: ownerB),
                "owner B must not attach to owner A's ownerless cleanup entry")
        require(!manager.release(owner: ownerA) && sessionLock.isHeld && controller.calls.map(\.enabled) == [false],
                "owner A retry must not restore underneath a rejected owner B")

        targetStatus = .live
        require(manager.release(owner: ownerA), "owner A should restore after identity recovery")
        require(manager.register(owner: ownerB, target: target, initialVisibilityProven: true) == .enabled,
                "owner B may register once owner A's pending cleanup is complete")
        require(manager.release(owner: ownerB), "owner B should restore its own registration")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func testJournalPendingLocalEntryBypassesAbandonedRecovery() {
        let controller = MockOcclusionController()
        let stateStore = MockOcclusionStateStore()
        let lockName = "occlusion-local-entry-pending-\(UUID().uuidString)"
        let lockURL = SharedLock.sharedFileURL("mac-control-\(lockName).lock")
        let sessionLock = SharedLock(lockName)
        let target = identity(pid: 96, start: 156, windowID: 31)
        let ownerA = UUID()
        let ownerB = UUID()
        let manager = WindowOcclusionKeepAlive(
            controller: controller, targetStatus: { _ in .live },
            sessionLock: sessionLock, stateStore: stateStore,
            currentProcessIdentity: { processIdentity(pid: 97, start: 157) },
            processIdentityStatus: { _ in .live })
        stateStore.failNextSaveAfterWriting = true
        controller.failNextRestore = true

        require(manager.register(owner: ownerA, target: target, initialVisibilityProven: true).status == "failed",
                "a save error after writing followed by a restore error should leave local cleanup pending")
        require(stateStore.record?.target == target && sessionLock.isHeld && manager.hasManagedState,
                "the local entry and its journal should remain owned by this process")
        let blocked = manager.register(owner: ownerB, target: target, initialVisibilityProven: true)
        require(blocked.status == "failed" && sessionLock.isHeld && !manager.isRegistered(owner: ownerB),
                "a live local journal must be resolved through its entry, not abandoned-journal recovery")

        manager.pruneClosedWindows()
        require(controller.enabledByWindow[target.windowID] == true && stateStore.record == nil,
                "local cleanup should restore and clear its own journal")
        require(!sessionLock.isHeld && !manager.hasManagedState,
                "successful local cleanup should release the lock")
        try? FileManager.default.removeItem(at: lockURL)
    }

    private static func makeManager(_ controller: MockOcclusionController) -> WindowOcclusionKeepAlive {
        WindowOcclusionKeepAlive(controller: controller, targetStatus: { _ in .live })
    }

    private static func processIdentity(pid: Int32, start: Int) -> OcclusionProcessIdentity {
        OcclusionProcessIdentity(pid: pid, processStartSeconds: start, processStartMicroseconds: 1)
    }

    private static func identity(pid: Int32, start: Int, windowID: UInt32) -> OcclusionWindowIdentity {
        OcclusionWindowIdentity(pid: pid,
                                processStart: timeval(tv_sec: start, tv_usec: 123),
                                windowID: windowID)
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }
}
