import Combine
import Foundation
import ApplicationServices

/// Owns the menu-bar handoff. A pause is acknowledged only after the app obtains the same
/// cross-process input lock as every helper, proving earlier input has drained.
@MainActor
final class UserHandoffCoordinator: ObservableObject {
    static let shared = UserHandoffCoordinator()

    @Published private(set) var isPaused = false
    @Published private(set) var isChanging = false
    @Published private(set) var isReturningControl = false
    @Published private(set) var isAcknowledged = false
    @Published private(set) var problem: String?

    private var hasStarted = false
    private var acknowledgedPauseLock: SharedLock?
    private var localHIDActivityDetector = LocalHIDActivityDetector()
    private var localHIDActivityTimer: Timer?

    var shouldPreventTermination: Bool {
        UserHandoffInputGate.blocksTermination(isPaused: isPaused, isChanging: isChanging)
    }

    private init() {}

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        let baselineAvailable = establishLocalHIDActivityBaseline()
        do {
            let state = try UserHandoffStateStore.read()
            isPaused = state.isPaused
            if !baselineAvailable {
                change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
            } else if state.isPaused {
                change(to: true)
            } else {
                startLocalHIDActivityTimer()
            }
        } catch {
            // An unreadable state must not be represented as permission to let agents continue.
            isPaused = true
            isAcknowledged = false
            problem = String(localized: "MacControl could not verify the local handoff state. Agent input is blocked until you return control.")
        }
    }

    func toggle() {
        guard !isChanging else { return }
        change(to: !isPaused)
    }

    func retryPauseConfirmation() {
        guard isPaused, !isChanging else { return }
        change(to: true)
    }

    func returnControl() {
        guard isPaused, !isChanging else { return }
        guard establishLocalHIDActivityBaseline() else {
            problem = localHIDMonitoringUnavailableMessage
            return
        }
        startLocalHIDActivityTimer()
        change(to: false)
    }

    private func change(to requestedPause: Bool, issueAfterSuccess: String? = nil) {
        guard !isChanging else { return }
        isChanging = true
        isReturningControl = !requestedPause
        if requestedPause { isAcknowledged = false }
        problem = nil
        let existingPauseLock = requestedPause ? nil : acknowledgedPauseLock

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var completedState: UserHandoffState?
            var completedPauseLock: SharedLock?
            var retainedLockAfterFailure: SharedLock?
            var recoveredState: UserHandoffState?
            var issue: String?
            var acknowledged = false

            do {
                let cancellation = Cancellation()
                if requestedPause {
                    let lock = SharedLock("input")
                    let current = try UserHandoffStateStore.read()
                    let paused = current.isPaused
                        ? current
                        : UserHandoffState(isPaused: true, epoch: UUID())
                    if !current.isPaused { try UserHandoffStateStore.write(paused) }
                    guard try lock.lock(timeout: 15, cancellation: cancellation) else {
                        throw UserHandoffCoordinatorError.inputDidNotDrain
                    }
                    do {
                        guard try UserHandoffStateStore.read() == paused else {
                            throw UserHandoffCoordinatorError.stateChanged
                        }
                    } catch {
                        lock.unlock()
                        throw error
                    }
                    completedState = paused
                    completedPauseLock = lock
                } else {
                    let lock = existingPauseLock ?? SharedLock("input")
                    guard try lock.lock(timeout: 15, cancellation: cancellation) else {
                        throw UserHandoffCoordinatorError.inputDidNotDrain
                    }
                    do {
                        let resumed = UserHandoffState(isPaused: false, epoch: UUID())
                        try UserHandoffStateStore.write(resumed)
                        completedState = resumed
                        lock.unlock()
                    } catch {
                        // Keep the gate closed if the durable resume transition fails. The user can retry.
                        retainedLockAfterFailure = lock
                        throw error
                    }
                }
                acknowledged = true
            } catch UserHandoffCoordinatorError.inputDidNotDrain {
                issue = String(localized: "MacControl input is blocked, but an earlier action has not finished. Wait, then confirm the pause again before using the Mac.")
                recoveredState = try? UserHandoffStateStore.read()
            } catch {
                issue = requestedPause
                    ? String(localized: "MacControl could not save or confirm the pause. Do not take control until the menu reports that MacControl is paused.")
                    : String(localized: "MacControl could not confirm that input is stopped. It remains paused; try returning control again.")
                recoveredState = try? UserHandoffStateStore.read()
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isChanging = false
                self.isReturningControl = false
                self.isAcknowledged = acknowledged
                self.problem = issue ?? issueAfterSuccess
                if let completedState {
                    self.isPaused = completedState.isPaused
                    self.acknowledgedPauseLock = completedState.isPaused ? completedPauseLock : nil
                } else if let recoveredState {
                    self.isPaused = recoveredState.isPaused
                } else if requestedPause {
                    // Preserve fail-closed UI if the state became unreadable during a pause attempt.
                    self.isPaused = true
                }
                if let retainedLockAfterFailure {
                    self.acknowledgedPauseLock = retainedLockAfterFailure
                }
            }
        }
    }

    private func establishLocalHIDActivityBaseline() -> Bool {
        localHIDActivityDetector.start(
            sample: currentLocalHIDActivitySample(),
            at: ProcessInfo.processInfo.systemUptime
        )
    }

    private func startLocalHIDActivityTimer() {
        guard localHIDActivityTimer == nil else { return }
        localHIDActivityTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.watchForLocalHIDActivity() }
        }
    }

    private func watchForLocalHIDActivity() {
        guard !isPaused, !isChanging else { return }
        let result = localHIDActivityDetector.observe(
            sample: currentLocalHIDActivitySample(),
            at: ProcessInfo.processInfo.systemUptime
        )
        switch result {
        case .noActivity:
            return
        case .keyboardActivity, .mouseActivity:
            change(to: true)
        case .unavailable:
            change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
        }
    }

    private func currentLocalHIDActivitySample() -> LocalHIDActivitySample {
        LocalHIDActivitySample(
            keyboardAge: LocalHIDActivitySample.minimumKeyboardAge { eventKind in
                CGEventSource.secondsSinceLastEventType(
                    .hidSystemState,
                    eventType: Self.eventType(for: eventKind)
                )
            },
            mouseAge: Self.minimumHIDEventAge(for: Self.mouseHIDEventTypes)
        )
    }

    private static func eventType(for eventKind: LocalHIDKeyboardEventKind) -> CGEventType {
        switch eventKind {
        case .keyDown: .keyDown
        case .flagsChanged: .flagsChanged
        }
    }

    private static func minimumHIDEventAge(for eventTypes: [CGEventType]) -> TimeInterval {
        let ages = eventTypes.map {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0)
        }
        guard !ages.isEmpty,
              ages.allSatisfy({ ($0.isFinite && $0 >= 0) || $0 == .infinity })
        else { return .nan }
        return ages.min() ?? .nan
    }

    private static let mouseHIDEventTypes: [CGEventType] = [
        .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
    ]

    private var localHIDMonitoringUnavailableMessage: String {
        String(localized: "MacControl could not monitor local keyboard and mouse activity. Agent input is blocked until you return control.")
    }
}

private enum UserHandoffCoordinatorError: Error {
    case inputDidNotDrain
    case stateChanged
}
