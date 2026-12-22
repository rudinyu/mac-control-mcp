import Combine
import AppKit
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
    private var curtainShortcutPolicy = CurtainShortcutActivityPolicy()
    /// Set by the Screen Curtain. Until then its shortcut gets no exemption from the automatic pause.
    var curtainIsOff: () -> Bool = { false }
    private var frontmostApplicationChangeDetector = FrontmostApplicationChangeDetector()
    private lazy var frontmostApplicationActivationMonitor = FrontmostApplicationActivationMonitor(
        notificationCenter: NSWorkspace.shared.notificationCenter,
        notificationName: NSWorkspace.didActivateApplicationNotification,
        identityReader: { notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return nil
            }
            return Self.identity(for: application)
        }
    )
    private var localHIDActivityTimer: Timer?

    /// This app already holds the input lock for the user, so no helper can be sending input. The Screen Curtain
    /// relies on that lease instead of taking the lock again, which would block on this app itself.
    var holdsInputLock: Bool {
        !isChanging && acknowledgedPauseLock?.isHeld == true
    }

    var shouldPreventTermination: Bool {
        UserHandoffInputGate.blocksTermination(isPaused: isPaused,
                                               isChanging: isChanging,
                                               isAcknowledged: isAcknowledged)
    }

    var requiresQuitConfirmation: Bool {
        UserHandoffInputGate.requiresQuitConfirmation(isPaused: isPaused,
                                                      isChanging: isChanging,
                                                      isAcknowledged: isAcknowledged)
    }

    private init() {}

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        let hidBaselineAvailable = establishLocalHIDActivityBaseline()
        let frontmostApplicationBaselineAvailable = establishFrontmostApplicationBaseline()
        do {
            let state = try UserHandoffStateStore.read()
            isPaused = state.isPaused
            if !hidBaselineAvailable {
                change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
            } else if !frontmostApplicationBaselineAvailable {
                change(to: true, issueAfterSuccess: frontmostApplicationMonitoringUnavailableMessage)
            } else if state.isPaused {
                change(to: true)
            } else {
                startLocalHIDActivityTimer()
            }
        } catch {
            // An unreadable state must not be represented as permission to let agents continue.
            frontmostApplicationActivationMonitor.stop()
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
        guard establishFrontmostApplicationBaseline() else {
            problem = frontmostApplicationMonitoringUnavailableMessage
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
        // Also reused to confirm a pause: a failed return keeps the lock, and a second holder would wait for it.
        let existingPauseLock = acknowledgedPauseLock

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
                    let lock = existingPauseLock ?? SharedLock("input")
                    let wasHeld = lock.isHeld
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
                        if !wasHeld { lock.unlock() }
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
                if self.isPaused {
                    self.frontmostApplicationActivationMonitor.stop()
                }
            }
        }
    }

    /// The person at the Mac pressed the shortcut that covers the displays. Agents are meant to continue behind the
    /// curtain, so this key press does not hand control over. It never ends a pause that has already started.
    func curtainShortcutWillCoverDisplays() {
        guard !isPaused, !isChanging else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        // A click or movement just before the shortcut still means someone is using the Mac.
        guard !mouseMovedSinceBaseline(at: uptime) else { return }
        curtainShortcutPolicy.shortcutPressed(at: uptime)
        if !restartLocalHIDActivityBaseline() {
            change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
        }
    }

    private func mouseMovedSinceBaseline(at uptime: TimeInterval) -> Bool {
        localHIDActivityDetector.isNewerThanBaseline(
            age: Self.minimumHIDEventAge(for: Self.mouseHIDEventTypes), at: uptime)
    }

    private func curtainShortcutDecision() -> CurtainShortcutActivityPolicy.Decision {
        let uptime = ProcessInfo.processInfo.systemUptime
        let keyDownAge = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        return curtainShortcutPolicy.decide(
            curtainIsOff: curtainIsOff(),
            keyDown: localHIDActivityDetector.isNewerThanBaseline(age: keyDownAge, at: uptime),
            mouse: mouseMovedSinceBaseline(at: uptime),
            modifiers: Self.heldModifiers(), at: uptime)
    }

    private static func heldModifiers() -> CurtainShortcutModifiers {
        let flags = CGEventSource.flagsState(.hidSystemState)
        return CurtainShortcutModifiers(control: flags.contains(.maskControl), option: flags.contains(.maskAlternate),
                                        command: flags.contains(.maskCommand), shift: flags.contains(.maskShift))
    }

    private func establishLocalHIDActivityBaseline() -> Bool {
        curtainShortcutPolicy.reset()
        return restartLocalHIDActivityBaseline()
    }

    private func restartLocalHIDActivityBaseline() -> Bool {
        localHIDActivityDetector.start(
            sample: currentLocalHIDActivitySample(),
            at: ProcessInfo.processInfo.systemUptime
        )
    }

    private func establishFrontmostApplicationBaseline() -> Bool {
        let identity = currentFrontmostApplicationIdentity()
        guard frontmostApplicationChangeDetector.start(identity: identity) else {
            frontmostApplicationActivationMonitor.stop()
            return false
        }
        return frontmostApplicationActivationMonitor.start(baselineIdentity: identity) { [weak self] change in
            Task { @MainActor [weak self] in
                self?.handleFrontmostApplicationActivation(change)
            }
        }
    }

    private func startLocalHIDActivityTimer() {
        guard localHIDActivityTimer == nil else { return }
        localHIDActivityTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.watchForLocalInputAndFrontmostApplication() }
        }
    }

    private func watchForLocalInputAndFrontmostApplication() {
        guard !isPaused, !isChanging else { return }
        let result = localHIDActivityDetector.observe(
            sample: currentLocalHIDActivitySample(),
            at: ProcessInfo.processInfo.systemUptime
        )
        switch result {
        case .noActivity:
            curtainShortcutPolicy.noActivity(modifiers: Self.heldModifiers())
        case .keyboardActivity:
            switch curtainShortcutDecision() {
            case .pause:
                change(to: true)
                return
            case .wait:
                break
            case .accept:
                guard restartLocalHIDActivityBaseline() else {
                    change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
                    return
                }
            }
        case .mouseActivity:
            change(to: true)
            return
        case .unavailable:
            change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
            return
        }

        switch frontmostApplicationChangeDetector.observe(identity: currentFrontmostApplicationIdentity()) {
        case .unchanged:
            return
        case .changed:
            change(to: true, issueAfterSuccess: frontmostApplicationChangedMessage)
        case .unavailable:
            change(to: true, issueAfterSuccess: frontmostApplicationMonitoringUnavailableMessage)
        }
    }

    private func handleFrontmostApplicationActivation(_ activationChange: FrontmostApplicationChange) {
        guard !isPaused, !isChanging, activationChange.requiresPause else { return }
        switch activationChange {
        case .unchanged:
            return
        case .changed:
            self.change(to: true, issueAfterSuccess: frontmostApplicationChangedMessage)
        case .unavailable:
            self.change(to: true, issueAfterSuccess: frontmostApplicationMonitoringUnavailableMessage)
        }
    }

    private func currentFrontmostApplicationIdentity() -> FrontmostApplicationIdentity? {
        guard let application = NSWorkspace.shared.frontmostApplication else { return nil }
        return Self.identity(for: application)
    }

    private static func identity(for application: NSRunningApplication) -> FrontmostApplicationIdentity? {
        FrontmostApplicationIdentity(
            bundleIdentifier: application.bundleIdentifier,
            processIdentifier: application.processIdentifier,
            processStartTime: application.launchDate?.timeIntervalSince1970
        )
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

    private var frontmostApplicationMonitoringUnavailableMessage: String {
        String(localized: "MacControl could not verify the frontmost application. Agent input is blocked until you return control.")
    }

    private var frontmostApplicationChangedMessage: String {
        String(localized: "MacControl paused because the frontmost application changed. Return control to continue.")
    }
}

private enum UserHandoffCoordinatorError: Error {
    case inputDidNotDrain
    case stateChanged
}
