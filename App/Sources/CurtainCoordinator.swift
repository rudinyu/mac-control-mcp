import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin
import SwiftUI

// The durable Application Support marker is private to the menu app. Standalone servers use only the
// app-neutral CurtainIPCStore publication and one-shot request files.
private enum CurtainOwnerStateStore {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent("MacControl", isDirectory: true)
            .appendingPathComponent("curtain-state", isDirectory: false)
    }

    static func reading(now: Date = Date()) -> CurtainReading {
        CurtainStateStore.reading(at: fileURL, now: now)
    }

    static func write(_ phase: CurtainPhase, now: Date = Date()) throws {
        try CurtainStateStore.write(phase, at: fileURL, now: now)
    }
}

@MainActor
final class CurtainCoordinator: ObservableObject {
    static let shared = CurtainCoordinator()

    @Published private(set) var phase: CurtainPhase
    private var panels: [NSPanel] = []
    private var screenObserver: NSObjectProtocol?
    private var lockTimer: Timer?
    private var transitionTimer: Timer?
    private var transitionTarget: CurtainPhase?
    private var transitionDeadline: Date?
    // Set for a cover requested by an agent, which must not complete once the user takes control.
    private var transitionIsAgentRequest = false
    private var transitionStartedOff = false
    private var hotKey: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    // Taken only while the curtain can be restored with it, so Escape works as usual at any other time.
    private var escapeKey: EventHotKeyRef?
    private var escapeHold = EscapeHold()
    private var hints: [NSTextField] = []
    private let inputLock = SharedLock("input")
    private let recordingLock = SharedLock("recording")
    private let coordinatorID = UUID().uuidString
    private var ownerStartedAt: TimeInterval = 0
    private var isStarted = false
    private var hiddenForNativeLock = false
    private var lastHeartbeat = Date.distantPast
    // Lock when used at the Mac: input from the keyboard or mouse after armedAt locks the Mac, and the unlock
    // that follows restores the desktop, since the person who unlocked it is the user.
    @Published private(set) var lockOnLocalUse = UserDefaults.standard.bool(forKey: lockOnLocalUseKey)
    private var armedAt = Date.distantFuture
    private var lastHotKeyAt = Date.distantPast
    private var lockRequestedAt: Date?
    private var lockedForLocalUse = false

    var isActive: Bool { phase == .active }
    var ipcCoordinatorID: String { coordinatorID }

    func setLockOnLocalUse(_ on: Bool) {
        if on && lockScreenFunction == nil {
            SetupModel.shared.note("Screen Curtain: this macOS does not offer the lock MacControl uses, so Lock the Mac When Someone Uses It stays off.")
            lockOnLocalUse = false
            return
        }
        lockOnLocalUse = on
        UserDefaults.standard.set(on, forKey: lockOnLocalUseKey)
        armedAt = Date().addingTimeInterval(localUseGraceSeconds)
        SetupModel.shared.note("Screen Curtain: lock when used at the Mac \(on ? "on" : "off").", show: false)
    }

    private init() {
        phase = .off
    }

    // SwiftUI may create an observed coordinator in a duplicate app process before AppDelegate checks.
    // Keep construction inert; only the process that passes the single-instance check calls start().
    func start() {
        guard !isStarted else { return }
        isStarted = true
        // The recorded phase, not the checked one: after a crash the marker is stale, and the curtain
        // that was on should come back instead of being left as a fault.
        ownerStartedAt = NSRunningApplication(processIdentifier: getpid())?.launchDate?.timeIntervalSince1970 ?? 0
        phase = CurtainOwnerStateStore.reading().recorded
        installRecoveryHotKey()
        UserHandoffCoordinator.shared.curtainMayCoverDisplays = { [weak self] in self?.phase != .off }
        UserHandoffCoordinator.shared.curtainIsOff = { [weak self] in
            // Without a registered shortcut, those keys are ordinary local input.
            guard let self, self.hotKey != nil else { return false }
            return self.phase == .off
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.screensChanged() }
        }
        lockTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateForNativeLock()
                self?.confirmCoverage()
                self?.watchForLocalUse()
                self?.watchEscape()
                self?.consumeEnableRequest()
            }
        }
        if phase == .active || phase == .preparing || phase == .releasing {
            beginTransition(to: .active)
        } else {
            do {
                try record(phase)
            } catch {
                phase = .fault
                try? record(.fault)
            }
        }
    }

    // Control-Command-B is reserved for local recovery. It is handled by the app,
    // while the MCP helper blocks synthetic keyboard input whenever the curtain is active.
    private func installRecoveryHotKey() {
        var eventTypes = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let installed = InstallEventHandler(GetApplicationEventTarget(), curtainHotKeyHandler, eventTypes.count, &eventTypes,
                                            nil, &eventHandler)
        SetupModel.shared.note("Screen Curtain: hotkey event handler install returned \(installed).", show: false)
        guard installed == noErr else { return }
        let identifier = EventHotKeyID(signature: curtainHotKeySignature, id: toggleKeyID)
        let registered = RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(controlKey | cmdKey), identifier,
                                             GetApplicationEventTarget(), 0, &hotKey)
        SetupModel.shared.note("Screen Curtain: hotkey registration returned \(registered).", show: false)
        if registered != noErr { hotKey = nil }
    }

    // Several keys at once are hard to press in the dark, so holding Escape restores the displays too. Not while the Mac
    // locks on local use: there the hint would tell anyone nearby how to get past that lock.
    private func watchEscape() {
        let now = ProcessInfo.processInfo.systemUptime
        let offered = !panels.isEmpty && (phase == .active || phase == .fault) && !lockOnLocalUse
            && !hiddenForNativeLock && !sessionIsLocked
        if offered, escapeKey == nil, eventHandler != nil {
            escapeHold = EscapeHold()
            let identifier = EventHotKeyID(signature: curtainHotKeySignature, id: escapeKeyID)
            let registered = RegisterEventHotKey(UInt32(kVK_Escape), 0, identifier, GetApplicationEventTarget(), 0, &escapeKey)
            if registered != noErr { escapeKey = nil }
        } else if !offered, let key = escapeKey, !escapeHold.isHeld(at: now) {
            // Kept until the key is up, or its repeats would reach the app behind the curtain.
            UnregisterEventHotKey(key)
            escapeKey = nil
        }
        hints.forEach { $0.isHidden = !(offered && escapeKey != nil) }
        if offered, escapeHold.completes(at: now) {
            SetupModel.shared.note("Screen Curtain: Escape was held; restoring the displays.", show: false)
            restore()
        }
    }

    func escapeChanged(isDown: Bool) {
        if isDown { escapeHold.press(at: ProcessInfo.processInfo.systemUptime) } else { escapeHold.release() }
    }

    func toggleFromLocalHotKey() {
        lastHotKeyAt = Date()
        switch phase {
        case .off:
            UserHandoffCoordinator.shared.curtainShortcutWillCoverDisplays()
            enable()
        case .active:
            restore()
        case .preparing, .releasing:
            break
        case .fault:
            restore()
        }
    }

    private func enable() {
        beginTransition(to: .active)
    }

    // Only a person restores the displays this way, so agents pause first. The regular check for local input can run
    // after a quick key press has already removed the curtain, and would then give up only the app in front.
    private func restore() {
        UserHandoffCoordinator.shared.pause()
        beginTransition(to: .off)
    }

    private func beginTransition(to target: CurtainPhase, until deadline: Date? = nil) {
        guard target == .active || target == .off, !sessionIsLocked else { return }
        if let deadline, Date() >= deadline { return }
        let previousPhase = phase
        let interim: CurtainPhase = target == .active ? .preparing : .releasing
        do {
            try record(interim)
            phase = interim
            transitionTarget = target
            transitionStartedOff = previousPhase == .off
            transitionIsAgentRequest = deadline != nil
            transitionDeadline = min(Date().addingTimeInterval(10), deadline ?? .distantFuture)
            advanceTransition()
        } catch {
            // No panel transition starts unless the non-off state is published. Keep the existing
            // confirmed phase and restore its IPC view; the owner marker was not changed.
            phase = previousPhase
            do {
                // record(interim) writes IPC first, so the durable owner marker still holds previousPhase.
                try CurtainIPCStore.publish(previousPhase, coordinatorID: coordinatorID,
                                            ownerStartedAt: ownerStartedAt)
                lastHeartbeat = Date()
            } catch {
                SetupModel.shared.note("Screen Curtain: could not restore the previous private status publication (\(error.localizedDescription)); helpers will fail closed until it can be refreshed.", show: false)
            }
            SetupModel.shared.note("Screen Curtain: could not publish the transition; the previous curtain state remains in effect (\(error.localizedDescription)).", show: false)
        }
    }

    private func advanceTransition() {
        guard let target = transitionTarget else { return }
        do {
            let handoff = UserHandoffCoordinator.shared
            let step = CurtainHandoffPolicy.step(agentRequest: transitionIsAgentRequest, isPaused: handoff.isPaused,
                                                 isChanging: handoff.isChanging, holdsInputLock: handoff.holdsInputLock)
            if step == .abandon {
                // The user took control while this request waited for input to drain. No panel is up yet.
                transitionTimer?.invalidate()
                transitionTimer = nil
                transitionTarget = nil
                try record(.off)
                phase = .off
                return
            }
            let handoffHoldsInputLock = step == .useHeldInputLock
            guard try handoffHoldsInputLock || inputLock.tryLock() else {
                if Date() >= (transitionDeadline ?? .distantPast) {
                    transitionTimer?.invalidate()
                    transitionTimer = nil
                    transitionTarget = nil
                    failTransition(to: target, reason: "input was still in progress")
                    return
                }
                if transitionTimer == nil {
                    transitionTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
                        Task { @MainActor in
                            guard let self, self.transitionTarget != nil else { timer.invalidate(); return }
                            self.advanceTransition()
                        }
                    }
                }
                return
            }
            defer { if !handoffHoldsInputLock { inputLock.unlock() } }
            transitionTimer?.invalidate()
            transitionTimer = nil
            transitionTarget = nil
            guard Date() < (transitionDeadline ?? .distantPast) else { throw CurtainError.requestExpired }
            if sessionIsLocked {
                panels.forEach { $0.orderOut(nil) }
                hiddenForNativeLock = true
                throw CurtainError.nativeSessionLocked
            }
            if target == .active {
                guard try recordingLock.tryLock() else { throw CurtainError.recordingInProgress }
                defer { recordingLock.unlock() }
                try showPanels()
                if sessionIsLocked {
                    panels.forEach { $0.orderOut(nil) }
                    hiddenForNativeLock = true
                    throw CurtainError.nativeSessionLocked
                }
                guard Date() < (transitionDeadline ?? .distantPast) else { throw CurtainError.requestExpired }
                try record(.active)
                phase = .active
                armedAt = Date().addingTimeInterval(localUseGraceSeconds)
            } else {
                panels.forEach { $0.orderOut(nil); $0.close() }
                panels.removeAll()
                hints.removeAll()
                try record(.off)
                phase = .off
            }
        } catch {
            if target == .off { try? showPanels() }
            failTransition(to: target, reason: String(describing: error))
        }
    }

    private func failTransition(to target: CurtainPhase, reason: String) {
        let next = CurtainTransitionFailure.phase(target: target, startedOff: transitionStartedOff,
                                                  panelsShown: !panels.isEmpty)
        if next == .off, (try? record(.off)) != nil {
            hiddenForNativeLock = false
            phase = .off
            SetupModel.shared.note("Screen Curtain: the displays were not covered (\(reason)); the curtain is still off.", show: false)
            return
        }
        phase = .fault
        try? record(.fault)
    }

    private func consumeEnableRequest() {
        let deadline: Date?
        do {
            deadline = try CurtainIPCStore.consumeEnableRequest(coordinatorID: coordinatorID)
        } catch {
            phase = .fault
            try? record(.fault)
            return
        }
        guard let deadline else { return }
        // The MCP server checks this too. Check again here because the session may lock between its request and
        // this timer tick; consuming while locked discards the request so unlocking cannot activate it later.
        guard CurtainHandoffPolicy.acceptsAgentRequest(phase: phase, sessionLocked: sessionIsLocked,
                                                       isPaused: UserHandoffCoordinator.shared.isPaused,
                                                       isChanging: UserHandoffCoordinator.shared.isChanging,
                                                       now: Date(), deadline: deadline) else { return }
        beginTransition(to: .active, until: deadline)
    }

    private func showPanels() throws {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { throw CurtainError.noDisplays }
        var newHints: [NSTextField] = []
        let replacement = screens.map { screen -> NSPanel in
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false, screen: screen)
            panel.identifier = NSUserInterfaceItemIdentifier("mac-control-curtain")
            panel.level = .screenSaver
            panel.isOpaque = true
            panel.backgroundColor = .black
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            let hint = NSTextField(labelWithString: String(localized: "Hold Esc for 2 seconds to show the screen"))
            hint.textColor = NSColor(white: 0.45, alpha: 1)
            hint.font = .systemFont(ofSize: 15)
            hint.isHidden = true
            hint.translatesAutoresizingMaskIntoConstraints = false
            if let content = panel.contentView {
                content.addSubview(hint)
                NSLayoutConstraint.activate([hint.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                                             hint.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -80)])
                newHints.append(hint)
            }
            panel.orderFrontRegardless()
            return panel
        }
        guard replacement.count == screens.count, replacement.allSatisfy(\.isVisible) else {
            replacement.forEach { $0.close() }
            throw CurtainError.coverageUnavailable
        }
        panels.forEach { $0.close() }
        panels = replacement
        hints = newHints
        hiddenForNativeLock = false
    }

    private func screensChanged() {
        guard phase == .active else { return }
        if sessionIsLocked {
            panels.forEach { $0.orderOut(nil) }
            hiddenForNativeLock = true
            return
        }
        beginTransition(to: .active)
    }

    private func updateForNativeLock() {
        guard phase == .active else { return }
        if sessionIsLocked {
            if !hiddenForNativeLock {
                panels.forEach { $0.orderOut(nil) }
                hiddenForNativeLock = true
            }
        } else if hiddenForNativeLock {
            if lockedForLocalUse {
                // The person who just unlocked the Mac is the user, so the desktop comes back.
                lockedForLocalUse = false
                SetupModel.shared.note("Screen Curtain: unlocked after a lock for local use; restoring the displays.", show: false)
                beginTransition(to: .off)
            } else {
                beginTransition(to: .active)
            }
        }
    }

    // Keyboard and mouse input in the HID state comes from the Mac's own keyboard and mouse, or from a program
    // posting there. While the curtain is active, mac-control posts nothing there: its keyboard and mouse tools
    // are paused, and background input goes to an app's process. So any such input after a short grace locks
    // the Mac. Modifier keys are not counted, and the recovery shortcut's own key press is let through.
    private func watchForLocalUse() {
        let now = Date()
        if let requested = lockRequestedAt {
            if sessionIsLocked {
                lockRequestedAt = nil
                SetupModel.shared.note("Screen Curtain: the Mac locked after local use.", show: false)
            } else if now.timeIntervalSince(requested) > lockConfirmSeconds {
                failLocalUseLock("the Mac did not lock within \(Int(lockConfirmSeconds)) seconds")
            }
            return
        }
        guard lockOnLocalUse, phase == .active, !hiddenForNativeLock, !sessionIsLocked, now >= armedAt else { return }
        let age = localInputTypes.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
        switch LocalUseDecision.decide(now: now, armedAt: armedAt, inputAge: age, lastShortcutAt: lastHotKeyAt) {
        case .wait:
            return
        case .ignoreShortcut:
            armedAt = now
        case .lock:
            SetupModel.shared.note("Screen Curtain: keyboard or mouse used at the Mac; locking it.", show: false)
            guard let lock = lockScreenFunction else {
                failLocalUseLock("this macOS does not offer the lock MacControl uses")
                return
            }
            lockRequestedAt = now
            lockedForLocalUse = true
            // Whether it worked is read from the session on the next ticks, not from what the call returns.
            _ = lock()
        }
    }

    // The Mac did not lock: the curtain stays and agents pause until someone at the Mac restores the displays.
    private func failLocalUseLock(_ reason: String) {
        lockRequestedAt = nil
        lockedForLocalUse = false
        SetupModel.shared.note("Screen Curtain: \(reason) after local use; pausing agents.", show: false)
        phase = .fault
        do { try record(.fault) } catch {
            SetupModel.shared.note("Screen Curtain: could not record the fault (\(error.localizedDescription)); agents pause once the state goes stale.", show: false)
        }
    }

    // Active and transitioning states need a fresh heartbeat so a crashed or hung app cannot leave agents
    // working behind panels that are gone. Off and fault are published on phase changes only.
    private func confirmCoverage() {
        guard phase != .off, phase != .fault else { return }
        if phase == .active, !hiddenForNativeLock,
           panels.count != NSScreen.screens.count || !panels.allSatisfy(\.isVisible) {
            beginTransition(to: .active)
            return
        }
        guard Date().timeIntervalSince(lastHeartbeat) >= CurtainStateStore.heartbeatSeconds else { return }
        // If a heartbeat write fails, enter fault and try to publish fault; the non-off publication ages out
        // if that write also fails, so both helper generations fail closed.
        do {
            try record(phase)
        } catch {
            phase = .fault
            try? record(.fault)
        }
    }

    private func record(_ phase: CurtainPhase) throws {
        func publishIPC() throws {
            try CurtainIPCStore.publish(phase, coordinatorID: coordinatorID, ownerStartedAt: ownerStartedAt)
        }
        switch phase {
        case .preparing, .releasing, .active:
            // Invalidate an off publication before a panel can appear. If the owner marker write then fails,
            // new helpers still pause and older helpers retain the previous (uncovered or covered) truth.
            try publishIPC()
            try CurtainOwnerStateStore.write(phase)
        case .off:
            // Panels are already removed. Persist off for old helpers, then for new helpers. If the IPC write
            // fails, old helpers see off with no panels while new helpers retain the prior non-off publication.
            try CurtainOwnerStateStore.write(phase)
            try publishIPC()
        case .fault:
            var firstError: Error?
            do { try CurtainOwnerStateStore.write(phase) } catch { firstError = error }
            do { try publishIPC() } catch { if firstError == nil { firstError = error } }
            if let firstError { throw firstError }
        }
        lastHeartbeat = Date()
    }

    private var sessionIsLocked: Bool {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
    }
}

private let lockOnLocalUseKey = "curtainLockOnLocalUse"
private let curtainHotKeySignature = OSType(0x4D434354)
private let toggleKeyID: UInt32 = 1
private let escapeKeyID: UInt32 = 2
private let localUseGraceSeconds: TimeInterval = 2
private let lockConfirmSeconds: TimeInterval = 3

// SACLockScreenImmediate locks the session as Control-Command-Q does. It is in the login framework that macOS uses
// for that, which is not public API, so it is looked up once and may be missing.
private let lockScreenFunction: (@convention(c) () -> Int32)? = {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
          let symbol = dlsym(handle, "SACLockScreenImmediate") else { return nil }
    return unsafeBitCast(symbol, to: (@convention(c) () -> Int32).self)
}()
private let localInputTypes: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved,
                                              .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]

private enum CurtainError: Error {
    case noDisplays
    case coverageUnavailable
    case recordingInProgress
    case nativeSessionLocked
    case requestExpired
}

private let curtainHotKeyHandler: EventHandlerUPP = { _, event, _ in
    guard let event else { return OSStatus(eventNotHandledErr) }
    let isDown = GetEventKind(event) == UInt32(kEventHotKeyPressed)
    var pressed = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
    guard status == noErr, pressed.signature == curtainHotKeySignature else { return OSStatus(eventNotHandledErr) }
    if pressed.id == escapeKeyID {
        Task { @MainActor in CurtainCoordinator.shared.escapeChanged(isDown: isDown) }
        return noErr
    }
    guard pressed.id == toggleKeyID, isDown else { return OSStatus(eventNotHandledErr) }
    Task { @MainActor in
        SetupModel.shared.note("Screen Curtain: recovery hotkey received.", show: false)
        CurtainCoordinator.shared.toggleFromLocalHotKey()
    }
    return noErr
}
