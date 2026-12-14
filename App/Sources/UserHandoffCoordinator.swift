import Combine
import Foundation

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

    var shouldPreventTermination: Bool {
        UserHandoffInputGate.blocksTermination(isPaused: isPaused, isChanging: isChanging)
    }

    private init() {}

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        do {
            let state = try UserHandoffStateStore.read()
            isPaused = state.isPaused
            if state.isPaused { change(to: true) }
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
        change(to: false)
    }

    private func change(to requestedPause: Bool) {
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
                self.problem = issue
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
}

private enum UserHandoffCoordinatorError: Error {
    case inputDidNotDrain
    case stateChanged
}
