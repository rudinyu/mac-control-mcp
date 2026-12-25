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
        terminationPolicyAllowsOnlySafeQuitPaths()
        atomicTransitionsChangeTheObservationEpoch(at: root)
        observationsStayScopedAfterHandoff()
        acknowledgedPauseRetainsTheSharedInputLock(at: root)
        queuedHelperAcquiresAfterPauseAndRefusesDispatch(at: root)
        stopEndsInputThatIsRunning(at: root)
        limitedReturnEndsByItself(at: root)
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

    private static func terminationPolicyAllowsOnlySafeQuitPaths() {
        check("idle resumed handoff permits ordinary termination",
              !UserHandoffInputGate.blocksTermination(isPaused: false,
                                                      isChanging: false,
                                                      isAcknowledged: false))
        check("stable acknowledged pause permits a quit request",
              !UserHandoffInputGate.blocksTermination(isPaused: true,
                                                      isChanging: false,
                                                      isAcknowledged: true))
        check("stable acknowledged pause requires explicit quit confirmation",
              UserHandoffInputGate.requiresQuitConfirmation(isPaused: true,
                                                            isChanging: false,
                                                            isAcknowledged: true))
        check("unacknowledged pause remains fail-closed for termination",
              UserHandoffInputGate.blocksTermination(isPaused: true,
                                                     isChanging: false,
                                                     isAcknowledged: false))
        check("unacknowledged pause does not offer a quit confirmation path",
              !UserHandoffInputGate.requiresQuitConfirmation(isPaused: true,
                                                             isChanging: false,
                                                             isAcknowledged: false))
        check("handoff transition blocks termination",
              UserHandoffInputGate.blocksTermination(isPaused: true,
                                                     isChanging: true,
                                                     isAcknowledged: true))
        check("handoff transition does not offer a quit confirmation path",
              !UserHandoffInputGate.requiresQuitConfirmation(isPaused: true,
                                                             isChanging: true,
                                                             isAcknowledged: true))
        check("stable paused handoff still blocks helper mutations",
              UserHandoffInputGate.blocksMutation(state: UserHandoffState(isPaused: true, epoch: UUID())))

        check("termination policy allows ordinary idle quit",
              AppTerminationPolicy.decision(curtainBlocks: false,
                                            agentDisplayBlocks: false,
                                            userHandoffBlocks: false,
                                            userHandoffRequiresConfirmation: false) == .allow)
        check("stable paused quit requires explicit confirmation",
              AppTerminationPolicy.decision(curtainBlocks: false,
                                            agentDisplayBlocks: false,
                                            userHandoffBlocks: false,
                                            userHandoffRequiresConfirmation: true) == .confirmPausedHandoff)
        check("termination policy cancels an in-progress handoff",
              AppTerminationPolicy.decision(curtainBlocks: false,
                                            agentDisplayBlocks: false,
                                            userHandoffBlocks: true,
                                            userHandoffRequiresConfirmation: true) == .cancel)
        check("termination policy cancels for pending Agent Display restore",
              AppTerminationPolicy.decision(curtainBlocks: false,
                                            agentDisplayBlocks: true,
                                            userHandoffBlocks: false,
                                            userHandoffRequiresConfirmation: true) == .cancel)
        for phase in [CurtainPhase.preparing, .active, .releasing, .fault] {
            check("termination policy cancels while Screen Curtain is \(phase.rawValue)",
                  AppTerminationPolicy.decision(curtainBlocks: phase.blocksDesktopInput,
                                                agentDisplayBlocks: false,
                                                userHandoffBlocks: false,
                                                userHandoffRequiresConfirmation: true) == .cancel)
        }
        check("termination policy allows quit with Screen Curtain off",
              AppTerminationPolicy.decision(curtainBlocks: CurtainPhase.off.blocksDesktopInput,
                                            agentDisplayBlocks: false,
                                            userHandoffBlocks: false,
                                            userHandoffRequiresConfirmation: false) == .allow)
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

    private static func limitedReturnEndsByItself(at root: URL) {
        do {
            let now = Date(timeIntervalSince1970: 2_000_000_000)
            let limit = UserHandoffState.returnLimit
            let returned = UserHandoffState(isPaused: false, epoch: UUID(), returnedUntil: now.addingTimeInterval(limit))
            try UserHandoffStateStore.write(returned, at: root)
            func paused(after seconds: TimeInterval) throws -> Bool {
                try UserHandoffStateStore.read(at: root, now: now.addingTimeInterval(seconds)).isPaused
            }
            try check("a limited return lets agents work", UserHandoffStateStore.read(at: root, now: now) == returned)
            try check("until its time is up", !paused(after: limit - 1) && paused(after: limit) && paused(after: limit * 10))
            try check("a clock that was set back ends it", paused(after: -60))
            try check("the ended return is still recognised as one", UserHandoffStateStore.read(at: root, now: now.addingTimeInterval(limit)).returnedUntil != nil)
            try UserHandoffStateStore.write(UserHandoffState(isPaused: false, epoch: UUID()), at: root)
            try check("a return at the Mac has no limit", !paused(after: limit * 10))

            guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else { return check("IPC directory exists", false) }
            let file = directory.appendingPathComponent("user-handoff-state", isDirectory: false)
            for (phase, line) in [("resumed", "until"), ("resumed", "until soon"), ("resumed", "2000000000"), ("paused", "until 2000000000")] {
                try Data("1\n\(phase)\n\(UUID().uuidString)\n\(line)\n".utf8).write(to: file)
                check("an unclear limit is rejected: \(phase) \(line)", (try? UserHandoffStateStore.read(at: root, now: now)) == nil)
            }
        } catch {
            check("limited returns can be saved: \(error)", false)
        }
    }

    private static func stopEndsInputThatIsRunning(at root: URL) {
        for tool in ["mac_computer_use", "mac_mouse", "mac_scroll", "mac_type_text", "mac_key"] {
            check("a stop ends running input: \(tool)", UserHandoffInputGate.endsRunningInput(tool: tool))
        }
        // These undo or confirm their own steps, so the pause waits for them instead.
        for tool in ["mac_agent_display", "mac_browser_action", "mac_paste_clipboard", "mac_window", "mac_screenshot"] {
            check("a stop lets this finish: \(tool)", !UserHandoffInputGate.endsRunningInput(tool: tool))
        }
        do {
            struct Stopped: Error {}
            let cancellation = Cancellation()
            cancellation.stopCheck = {
                if UserHandoffInputGate.blocksMutation(state: try UserHandoffStateStore.read(at: root)) { throw Stopped() }
            }
            try UserHandoffStateStore.write(UserHandoffState(isPaused: false, epoch: UUID()), at: root)
            try cancellation.check()
            try UserHandoffStateStore.write(UserHandoffState(isPaused: true, epoch: UUID()), at: root)
            do {
                try cancellation.check()
                check("a saved stop is noticed at the next check", false)
            } catch { check("a stop is not reported as a client's cancellation", error is Stopped) }
            check("a stop does not mark the request as cancelled", !cancellation.isCancelled)
            cancellation.cancel()
            do {
                try cancellation.check()
                check("a cancelled request stops", false)
            } catch { check("a client's cancellation comes first", error is CancelledError) }
        } catch {
            check("a stop can be saved while input runs: \(error)", false)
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

    private static func check(_ name: String, _ condition: @autoclosure () throws -> Bool) rethrows {
        if try !condition() { failures.append(name) }
    }
}
