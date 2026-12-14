import Darwin
import Foundation

@main
struct UserHandoffStateTests {
    private static var failures: [String] = []

    static func main() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-control-user-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        missingStateStartsResumed(at: root)
        terminationIsBlockedWhilePausedOrChanging()
        atomicTransitionsChangeTheObservationEpoch(at: root)
        observationsStayScopedAfterHandoff()
        acknowledgedPauseRetainsTheSharedInputLock(at: root)
        queuedHelperAcquiresAfterPauseAndRefusesDispatch(at: root)
        corruptStateFailsClosed(at: root)

        if failures.isEmpty {
            print("UserHandoffStateTests: all checks passed")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
    }

    private static func missingStateStartsResumed(at root: URL) {
        do {
            let state = try UserHandoffStateStore.read(at: root)
            check("missing state means the feature has never been enabled", state == .initial)
            check("initial state allows mutations", !UserHandoffInputGate.blocksMutation(state: state))
        } catch {
            check("missing state can be read", false)
        }
    }

    private static func terminationIsBlockedWhilePausedOrChanging() {
        check("orderly termination is allowed when handoff is resumed and idle",
              !UserHandoffInputGate.blocksTermination(isPaused: false, isChanging: false))
        check("orderly termination is blocked while user owns control",
              UserHandoffInputGate.blocksTermination(isPaused: true, isChanging: false))
        check("orderly termination is blocked during a handoff transition",
              UserHandoffInputGate.blocksTermination(isPaused: false, isChanging: true))
        check("termination policy returns allow when no coordinator blocks",
              AppTerminationPolicy.decision(agentDisplayBlocks: false,
                                            userHandoffBlocks: false) == .allow)
        check("termination policy cancels for handoff-owned control",
              AppTerminationPolicy.decision(agentDisplayBlocks: false,
                                            userHandoffBlocks: true) == .cancel)
        check("termination policy cancels for pending Agent Display restore",
              AppTerminationPolicy.decision(agentDisplayBlocks: true,
                                            userHandoffBlocks: false) == .cancel)
    }

    private static func atomicTransitionsChangeTheObservationEpoch(at root: URL) {
        let firstEpoch = UUID()
        let paused = UserHandoffState(isPaused: true, epoch: firstEpoch)
        do {
            try UserHandoffStateStore.write(paused, at: root)
            let readPaused = try UserHandoffStateStore.read(at: root)
            check("paused state round trips", readPaused == paused)
            check("paused state blocks input before dispatch", UserHandoffInputGate.blocksMutation(state: readPaused))

            let resumed = UserHandoffState(isPaused: false, epoch: UUID())
            try UserHandoffStateStore.write(resumed, at: root)
            let readResumed = try UserHandoffStateStore.read(at: root)
            check("resume state round trips", readResumed == resumed)
            check("resume allows input only after state update", !UserHandoffInputGate.blocksMutation(state: readResumed))
            check("handoff and resume invalidate old observations",
                  UserHandoffInputGate.observationsMustBeInvalidated(previousEpoch: firstEpoch,
                                                                    currentEpoch: readResumed.epoch))
            check("unchanged epoch preserves a fresh observation",
                  !UserHandoffInputGate.observationsMustBeInvalidated(previousEpoch: readResumed.epoch,
                                                                     currentEpoch: readResumed.epoch))
        } catch {
            check("private IPC state transitions round trip", false)
        }
    }

    private static func observationsStayScopedAfterHandoff() {
        let paused = UserHandoffState(isPaused: true, epoch: UUID())
        let resumed = UserHandoffState(isPaused: false, epoch: UUID())
        var history = UserHandoffObservationHistory()
        history.record(.screenshot, at: UserHandoffState.initial.epoch)
        history.record(.accessibility, at: UserHandoffState.initial.epoch)
        check("pause epoch invalidates previous observations", history.synchronize(to: paused.epoch))
        check("pause state blocks mutation", !history.allowsMutation(state: paused, requiringAnyOf: [.browserSnapshot]))
        check("resume epoch invalidates observations made while paused", history.synchronize(to: resumed.epoch))
        check("the pre-pause screenshot cannot authorize input after return",
              !history.allowsMutation(state: resumed, requiringAnyOf: [.screenshot]))
        check("pre-pause Accessibility refs cannot authorize input after return",
              !history.allowsMutation(state: resumed, requiringAnyOf: [.accessibility]))

        history.record(.screenshot, at: resumed.epoch)
        check("a fresh screenshot authorizes only screenshot-based input",
              history.allowsMutation(state: resumed, requiringAnyOf: [.screenshot]))
        history.record(.accessibility, at: resumed.epoch)
        check("a fresh Accessibility observation authorizes its input path",
              history.allowsMutation(state: resumed, requiringAnyOf: [.accessibility]))
        check("a fresh screenshot does not authorize an old browser ref",
              !history.allowsMutation(state: resumed, requiringAnyOf: [.browserSnapshot]))

        history.record(.browserTabs, at: resumed.epoch)
        check("a fresh tab list does not authorize an old browser ref",
              !history.allowsMutation(state: resumed, requiringAnyOf: [.browserSnapshot],
                                      browser: "chrome", tabID: 7))
        check("a disconnected browser response does not refresh old refs",
              !history.recordBrowserSnapshotResult([
                "structuredContent": ["browser": "chrome", "connected": false, "user_action_required": false,
                                      "tab_id": 7, "items": []]
              ], browser: "chrome", requestedTabID: 7, at: resumed.epoch))
        check("a browser response requiring user action does not refresh old refs",
              !history.recordBrowserSnapshotResult([
                "structuredContent": ["browser": "chrome", "connected": true, "user_action_required": true,
                                      "tab_id": 7, "items": []]
              ], browser: "chrome", requestedTabID: 7, at: resumed.epoch))
        check("a mismatched browser snapshot tab ID does not refresh old refs",
              !history.recordBrowserSnapshotResult([
                "structuredContent": ["browser": "chrome", "connected": true, "user_action_required": false,
                                      "tab_id": 8, "items": []]
              ], browser: "chrome", requestedTabID: 7, at: resumed.epoch))
        check("a snapshot reported for another browser does not refresh requested refs",
              !history.recordBrowserSnapshotResult([
                "structuredContent": ["browser": "firefox", "connected": true,
                                      "user_action_required": false, "tab_id": 7, "items": []]
              ], browser: "chrome", requestedTabID: 7, at: resumed.epoch))
        check("failed browser snapshots do not unlock old refs",
              !history.allowsMutation(state: resumed, requiringAnyOf: [.browserSnapshot],
                                      browser: "chrome", tabID: 7))
        check("a successful browser DOM snapshot retires old refs",
              history.recordBrowserSnapshotResult([
                "structuredContent": ["browser": "chrome", "connected": true, "user_action_required": false,
                                      "tab_id": 7, "items": []]
              ], browser: "chrome", requestedTabID: 7, at: resumed.epoch))
        check("a fresh DOM snapshot authorizes browser actions",
              history.allowsMutation(state: resumed, requiringAnyOf: [.browserSnapshot],
                                      browser: "chrome", tabID: 7))
        check("a snapshot from another Chrome tab does not authorize an old ref",
              !history.allowsMutation(state: resumed, requiringAnyOf: [.browserSnapshot],
                                      browser: "chrome", tabID: 8))
        check("a snapshot from another browser does not authorize an old ref",
              !history.allowsMutation(state: resumed, requiringAnyOf: [.browserSnapshot],
                                      browser: "firefox", tabID: 7))
    }

    private static func acknowledgedPauseRetainsTheSharedInputLock(at root: URL) {
        let sharedName = "user-handoff-test-\(UUID().uuidString)"
        let pausedLock = SharedLock(sharedName)
        let waitingHelperLock = SharedLock(sharedName)
        let cancellation = Cancellation()
        do {
            let appAcquired = try pausedLock.lock(timeout: 1, cancellation: cancellation)
            check("handoff acknowledgement takes the shared input lock", appAcquired)
            guard appAcquired else { return }
            let helperWasBlocked = try !waitingHelperLock.tryLock()
            check("another helper cannot take the lock while handoff is acknowledged", helperWasBlocked)

            let resumed = UserHandoffState(isPaused: false, epoch: UUID())
            try UserHandoffStateStore.write(resumed, at: root)
            pausedLock.unlock()

            let helperAcquired = try waitingHelperLock.lock(timeout: 1, cancellation: cancellation)
            check("the helper obtains the lock after durable resume publication", helperAcquired)
            let helperSawResumedState = helperAcquired
                && ((try? UserHandoffStateStore.read(at: root)) == resumed)
            check("the helper sees the new resume epoch after lock release", helperSawResumedState)
            waitingHelperLock.unlock()
        } catch {
            pausedLock.unlock()
            waitingHelperLock.unlock()
            check("shared input lock handoff sequence completes", false)
        }
    }

    private static func queuedHelperAcquiresAfterPauseAndRefusesDispatch(at root: URL) {
        let sharedName = "user-handoff-queued-test-\(UUID().uuidString)"
        let currentActionLock = SharedLock(sharedName)
        let queuedHelperLock = SharedLock(sharedName)
        let cancellation = Cancellation()
        defer {
            currentActionLock.unlock()
            queuedHelperLock.unlock()
        }

        do {
            let currentActionAcquired = try currentActionLock.lock(timeout: 1, cancellation: cancellation)
            check("current action holds the shared input lock", currentActionAcquired)
            guard currentActionAcquired else { return }

            let helperWasQueued = try !queuedHelperLock.tryLock()
            check("helper request queues behind the current lock owner", helperWasQueued)
            guard helperWasQueued else { return }

            let paused = UserHandoffState(isPaused: true, epoch: UUID())
            try UserHandoffStateStore.write(paused, at: root)
            currentActionLock.unlock()

            let helperAcquiredAfterPause = try queuedHelperLock.lock(timeout: 1, cancellation: cancellation)
            check("queued helper acquires the shared lock only after pause publication and release",
                  helperAcquiredAfterPause)
            guard helperAcquiredAfterPause else { return }

            let stateAfterLockAcquisition = try UserHandoffStateStore.read(at: root)
            var dispatchCount = 0
            if !UserHandoffInputGate.blocksMutation(state: stateAfterLockAcquisition) {
                dispatchCount += 1
            }
            check("queued helper reads paused state after lock acquisition and refuses dispatch",
                  stateAfterLockAcquisition == paused &&
                    UserHandoffInputGate.blocksMutation(state: stateAfterLockAcquisition) &&
                    dispatchCount == 0)
        } catch {
            check("queued helper pause sequence completes", false)
        }
    }

    private static func corruptStateFailsClosed(at root: URL) {
        do {
            guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else {
                check("IPC directory exists after a state write", false)
                return
            }
            let file = directory.appendingPathComponent("user-handoff-state", isDirectory: false)
            try Data("invalid\n".utf8).write(to: file)
            _ = chmod(file.path, mode_t(0o600))
            do {
                _ = try UserHandoffStateStore.read(at: root)
                check("corrupt handoff state is rejected", false)
            } catch {
                check("corrupt handoff state is rejected", true)
            }
        } catch {
            check("corrupt handoff fixture can be prepared", false)
        }
    }

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
}
