import Combine
import AppKit
import Foundation
import ApplicationServices
import SwiftUI

/// Owns the menu-bar handoff, and records which app the person at the Mac is using so that each Helper can leave
/// that app alone while other agents keep working. Only the person, a curtain that is not off, an older Helper, or
/// monitoring that fails pauses every agent. A pause is acknowledged only after the app obtains the same
/// cross-process input lock as every helper, proving earlier input has drained.
@MainActor
final class UserHandoffCoordinator: ObservableObject {
    static let shared = UserHandoffCoordinator()

    @Published private(set) var isPaused = false
    @Published private(set) var isChanging = false
    @Published private(set) var isReturningControl = false
    @Published private(set) var isAcknowledged = false
    @Published private(set) var problem: String?
    /// When agents pause again by themselves, after control was returned from a conversation.
    @Published private(set) var returnedUntil: Date?
    /// The same time on a clock that nobody can set back.
    private var returnEnds: ContinuousClock.Instant?

    private var hasStarted = false
    private var acknowledgedPauseLock: SharedLock?
    private var localHIDActivityDetector = LocalHIDActivityDetector()
    private var curtainShortcutPolicy = CurtainShortcutActivityPolicy()
    /// Set by the Screen Curtain. Until then its shortcut gets no exemption from the automatic pause.
    var curtainIsOff: () -> Bool = { false }
    /// Set by the Screen Curtain. Until then the displays count as covered, where any local use pauses every agent.
    var curtainMayCoverDisplays: () -> Bool = { true }
    private var activityRecord: UserActivityRecord?
    private var clickMonitor: Any?
    /// Keeps macOS from slowing the checks of a menu bar app, which would make agents wait for a record that expired.
    private var monitoringActivity: NSObjectProtocol?
    /// Apps the person clicked in since the last check, and the newest click the monitor saw, an agent's included.
    private var pendingClicks: [(apps: [ActivityProcess?], at: TimeInterval)] = []
    private var lastSeenClick: TimeInterval = 0
    private var lastClickLookup: TimeInterval = 0
    private var olderHelperCheck: (at: TimeInterval, found: Bool)?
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
            if !state.isPaused { noteLimit(state.returnedUntil) }
            if !hidBaselineAvailable {
                change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
            } else if !frontmostApplicationBaselineAvailable {
                change(to: true, issueAfterSuccess: frontmostApplicationMonitoringUnavailableMessage)
            } else if state.isPaused {
                change(to: true)
            } else if !startActivityRecord() {
                change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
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

    /// Only ever pauses: a click that lands just after another pause must not return control.
    func pause() {
        guard !isPaused, !isChanging else { return }
        change(to: true)
    }

    func retryPauseConfirmation() {
        guard isPaused, !isChanging else { return }
        change(to: true)
    }

    /// `limited` ends the return after a while, for an answer given away from the Mac.
    func returnControl(limited: Bool = false) {
        guard isPaused, !isChanging else { return }
        guard establishLocalHIDActivityBaseline() else {
            problem = localHIDMonitoringUnavailableMessage
            return
        }
        guard establishFrontmostApplicationBaseline() else {
            problem = frontmostApplicationMonitoringUnavailableMessage
            return
        }
        // Agents must look again at whatever was used during the pause.
        guard startActivityRecord() else {
            problem = localHIDMonitoringUnavailableMessage
            return
        }
        startLocalHIDActivityTimer()
        change(to: false, limited: limited)
    }

    /// Pauses again once the time allowed from a conversation is over. Called regularly.
    func pauseWhenLimitEnds() {
        guard !isPaused, !isChanging, let returnedUntil, let returnEnds,
              UserHandoffState.hasEnded(returnedUntil, now: Date()) || ContinuousClock.now >= returnEnds else { return }
        change(to: true, issueAfterSuccess: String(localized: "MacControl paused again because control returned from a conversation lasts 30 minutes."))
    }

    private func noteLimit(_ until: Date?) {
        returnedUntil = until
        returnEnds = until.map { ContinuousClock.now + .seconds(min(max($0.timeIntervalSinceNow, 0), UserHandoffState.returnLimit)) }
    }

    /// Whether a running Helper cannot check for itself which app the person is using, so its client must restart
    /// before control returns. Reads the process list, so call it for a decision, not while drawing.
    func hasOlderHelper() -> Bool {
        let found = RunningHelpers.includeOlderOne()
        olderHelperCheck = (ProcessInfo.processInfo.systemUptime, found)
        return found
    }

    private func change(to requestedPause: Bool, limited: Bool = false, issueAfterSuccess: String? = nil) {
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
                    // A return whose time is up reads as paused, but that pause is not saved yet.
                    let isSaved = current.isPaused && current.returnedUntil == nil
                    let paused = isSaved ? current : UserHandoffState(isPaused: true, epoch: UUID())
                    if !isSaved { try UserHandoffStateStore.write(paused) }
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
                        let resumed = UserHandoffState(
                            isPaused: false, epoch: UUID(),
                            returnedUntil: limited ? Date().addingTimeInterval(UserHandoffState.returnLimit) : nil)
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
                    self.noteLimit(completedState.returnedUntil)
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
            keyDownAge: keyDownAge,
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
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchForLocalInputAndFrontmostApplication() }
        }
        // Common modes keep it running while a menu is open or an alert waits.
        RunLoop.main.add(timer, forMode: .common)
        localHIDActivityTimer = timer
        monitoringActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching which app the user is using")
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.clickMask) { [weak self] event in
            MainActor.assumeIsolated { self?.noteClick(event) }
        }
    }

    /// Finds the app under a click when it happens; by the next check the pointer may be over another app. Reads the
    /// event's time, place, and sender only. Clicks need no permission to watch, unlike keys.
    private func noteClick(_ event: NSEvent) {
        lastSeenClick = max(lastSeenClick, event.timestamp)
        guard !isPaused, !isChanging, activityRecord != nil, let source = event.cgEvent else { return }
        let sender = Int32(truncatingIfNeeded: source.getIntegerValueField(.eventSourceUnixProcessID))
        guard sender <= 0 || !RunningHelpers.isHelper(sender) else { return }
        // Scrolling and dragging send many events; a button press always counts.
        let isPress = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
        guard isPress || event.timestamp - lastClickLookup > 0.1 else { return }
        lastClickLookup = event.timestamp
        pendingClicks.append((Self.processes(at: source.location), event.timestamp))
    }

    private func watchForLocalInputAndFrontmostApplication() {
        guard !isPaused, !isChanging else { return }
        let sample = currentLocalHIDActivitySample()
        let uptime = ProcessInfo.processInfo.systemUptime
        switch localHIDActivityDetector.observe(sample: sample, at: uptime) {
        case .noActivity:
            curtainShortcutPolicy.noActivity(modifiers: Self.heldModifiers(), at: uptime)
        case .keyboardActivity:
            switch curtainShortcutDecision() {
            case .pause:
                guard handleLocalInput(sample, at: uptime) else { return }
            case .wait:
                break
            case .accept:
                guard restartLocalHIDActivityBaseline() else {
                    change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
                    return
                }
            }
        case .mouseActivity:
            guard handleLocalInput(sample, at: uptime) else { return }
        case .unavailable:
            change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
            return
        }

        let change = frontmostApplicationChangeDetector.observe(identity: currentFrontmostApplicationIdentity())
        if change != .unchanged { handleFrontmostApplicationActivation(change) }
        guard !isPaused, !isChanging else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let record = activityRecord, !pendingClicks.isEmpty || now - record.checkedAt >= UserActivityRecord.heartbeatSeconds {
            _ = self.record { _ in }
        }
    }

    /// Someone used the keyboard or mouse. Returns false when that paused every agent.
    private func handleLocalInput(_ sample: LocalHIDActivitySample, at uptime: TimeInterval) -> Bool {
        guard !localUsePausesEveryAgent(at: uptime) else {
            change(to: true)
            return false
        }
        let clickAge = Self.minimumHIDEventAge(for: Self.mouseUseEventTypes)
        func eventTime(_ age: TimeInterval) -> TimeInterval? {
            guard localHIDActivityDetector.isNewerThanBaseline(age: age, at: uptime) else { return nil }
            return age.isFinite ? uptime - age : uptime
        }
        var input = LocalInputTimes(keyboard: eventTime(sample.keyboardAge), click: eventTime(clickAge),
                                    pointer: eventTime(sample.mouseAge))
        // The monitor already placed this click where it happened.
        if let click = input.click, click <= lastSeenClick + Self.clickMatchSeconds { input.click = nil }
        // Continues from the sample just read, so input during this check is seen by the next one.
        guard localHIDActivityDetector.start(sample: sample, at: uptime) else {
            change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
            return false
        }
        guard !input.isEmpty else { return true }
        let periods = UserActivityStore.runningPresences().flatMap(\.periods)
        return record { [previous = activityRecord?.frontmost] in
            // Keys such as Command-Tab can move to another app before this check, so both apps count.
            $0.noteInput(input, agentPeriods: periods, keyboardApps: [previous, Self.frontmostProcess()],
                         clickApps: CGEvent(source: nil).map { Self.processes(at: $0.location) } ?? [nil])
        }
    }

    /// A covered display or an older Helper leaves no way to give up only one app.
    private func localUsePausesEveryAgent(at uptime: TimeInterval) -> Bool {
        if curtainMayCoverDisplays() { return true }
        if let check = olderHelperCheck, uptime >= check.at, uptime - check.at < Self.olderHelperCheckSeconds { return check.found }
        return hasOlderHelper()
    }

    /// The apps whose windows are at a point, down to the first ordinary window, so a see-through panel in
    /// front does not hide the app that took the click. Reads only owners, layers, and frames.
    private static func processes(at point: CGPoint) -> [ActivityProcess?] {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return [nil] }
        var owners: [ActivityProcess?] = []
        for window in windows {
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point),
                  let pid = window[kCGWindowOwnerPID as String] as? NSNumber,
                  // macOS draws the menu bar itself; a click there goes to the app in front.
                  window[kCGWindowOwnerName as String] as? String != "Window Server" else { continue }
            owners.append(ActivityProcess(pid: pid.int32Value))
            if (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 { return owners }
        }
        // The desktop or the menu bar: the app in front may take the click.
        return owners + [frontmostProcess()]
    }

    private static func frontmostProcess() -> ActivityProcess? {
        NSWorkspace.shared.frontmostApplication.flatMap { ActivityProcess(pid: $0.processIdentifier) }
    }

    private func startActivityRecord() -> Bool {
        guard let writer = ActivityProcess.current else { return false }
        let front = Self.frontmostProcess()
        let record = UserActivityRecord(writer: writer, startedAt: ProcessInfo.processInfo.systemUptime, frontmost: front)
        guard (try? UserActivityStore.write(record)) != nil else { return false }
        activityRecord = record
        pendingClicks.removeAll()
        return true
    }

    /// Changes and saves the record. Agents could act on an app in use if it is not saved, so a failure pauses them all.
    private func record(_ update: (inout UserActivityRecord) -> Void) -> Bool {
        guard var record = activityRecord else {
            change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
            return false
        }
        for click in pendingClicks { record.noteInput(LocalInputTimes(click: click.at), keyboardApps: [], clickApps: click.apps) }
        pendingClicks.removeAll()
        update(&record)
        record.checkedAt = ProcessInfo.processInfo.systemUptime
        do {
            try UserActivityStore.write(record)
            activityRecord = record
            return true
        } catch {
            // Without further checks the saved record expires, so agents stop even if the pause cannot be saved either.
            activityRecord = nil
            change(to: true, issueAfterSuccess: localHIDMonitoringUnavailableMessage)
            return false
        }
    }

    private func handleFrontmostApplicationActivation(_ activationChange: FrontmostApplicationChange) {
        guard !isPaused, !isChanging, activationChange.requiresPause else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        guard !localUsePausesEveryAgent(at: uptime) else {
            change(to: true, issueAfterSuccess: activationChange == .changed
                ? frontmostApplicationChangedMessage : frontmostApplicationMonitoringUnavailableMessage)
            return
        }
        // The notification and the poll both report a change; a fresh baseline keeps it from counting twice.
        _ = establishFrontmostApplicationBaseline()
        let front = Self.frontmostProcess()
        guard front != activityRecord?.frontmost || front == nil else { return }
        let periods = UserActivityStore.runningPresences().flatMap(\.periods)
        let agentDidIt = periods.contains { $0.explainsActivation(of: front, at: uptime) }
        _ = record {
            $0.frontmost = front
            if !agentDidIt { $0.noteUse(of: front.map { [$0] }, at: uptime) }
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

    private static let olderHelperCheckSeconds: TimeInterval = 2
    private static let clickMatchSeconds: TimeInterval = 0.05
    private static let clickMask: NSEvent.EventTypeMask = [
        .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
    ]

    /// Mouse events that use an app, unlike moving the pointer over it.
    private static let mouseUseEventTypes: [CGEventType] = [
        .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
    ]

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

extension View {
    /// Asks before control returns while a client still runs a Helper that cannot tell which app the person is using.
    func returnControlConfirmation(isPresented: Binding<Bool>) -> some View {
        alert("Restart All Agent and MCP Clients Before Returning Control?", isPresented: isPresented) {
            Button("Cancel", role: .cancel) {}
            Button("I Restarted All Agent and MCP Clients; Return Control") { UserHandoffCoordinator.shared.returnControl() }
        } message: {
            Text("Stop and restart every agent and MCP client connected to MacControl before returning control. At least one of them still runs a Helper from before MacControl 0.128.21, which can use an old screenshot or Accessibility reference and cannot tell which app you are using.")
        }
    }
}

/// Returns control from the setup window, for when the menu bar icon is hidden or out of reach.
struct UserHandoffBanner: View {
    @ObservedObject private var handoff = UserHandoffCoordinator.shared
    @State private var showingConfirmation = false

    var body: some View {
        // A confirmation left open must not come back with the next pause. The stack is there without a banner too.
        VStack(spacing: 0) { banner }
            .onChange(of: handoff.isPaused) { _, _ in showingConfirmation = false }
    }

    @ViewBuilder private var banner: some View {
        if handoff.isPaused {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(handoff.isAcknowledged ? "Control handed to you" : "Waiting for MacControl Input…").font(.headline)
                    // Until the pause is confirmed this app does not hold the lock, so an agent may still act or read.
                    Text(handoff.isAcknowledged
                         ? "Agents cannot see or operate your apps until you return control."
                         : "The pause is not confirmed yet. An agent may still finish an action or read an app.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let problem = handoff.problem {
                        Text(verbatim: problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if !handoff.isAcknowledged, !handoff.isChanging {
                    Button("Confirm Pause") { handoff.retryPauseConfirmation() }
                }
                Button(handoff.isReturningControl ? "Waiting to Return Control…" : "Return Control to MacControl") {
                    if handoff.hasOlderHelper() { showingConfirmation = true } else { handoff.returnControl() }
                }
                .disabled(handoff.isChanging)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Color.orange.opacity(0.12))
            .returnControlConfirmation(isPresented: $showingConfirmation)
        }
    }
}
