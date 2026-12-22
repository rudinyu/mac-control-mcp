import AppKit
import Darwin
import Dispatch
import Foundation

private final class OperationPromptPanel: NSPanel {
    override var canBecomeKey: Bool { OperationPromptWindowPolicy.canBecomeKey }
    override var canBecomeMain: Bool { OperationPromptWindowPolicy.canBecomeMain }
}

/// A prompt owned by this Helper process. It is deliberately nonactivating, click-through, and
/// keyboard-inert; ScreenCaptureKit display filters exclude all windows from the Helper bundle.
final class OperationPromptPresenter {
    static let shared = OperationPromptPresenter()
    static var localizedDesktopName: String { String(localized: "Desktop") }
    static var localizedUnknownClientName: String { String(localized: "Unknown MCP client") }

    let instanceID = UUID()
    private var panel: OperationPromptPanel?
    private var clientLabel: NSTextField?
    private var locationLabel: NSTextField?
    private var visibilityToken: UUID?
    private let heartbeatLock = NSLock()
    private var heartbeat: DispatchSourceTimer?
    private let registrationReaperLock = NSLock()
    private let registrationReaperQueue = DispatchQueue(
        label: "tw.com.eaman.MacControl.operation-prompt-reaper", qos: .utility)
    private let registrationReaperQueueKey = DispatchSpecificKey<UInt8>()
    private var registrationReaper: DispatchSourceTimer?

    private init() {
        registrationReaperQueue.setSpecific(key: registrationReaperQueueKey, value: 1)
    }

    /// Runs one best-effort pass immediately, then reaps stale registrations while the server stays alive.
    func startRegistrationReaper() {
        registrationReaperLock.lock()
        guard registrationReaper == nil else {
            registrationReaperLock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: registrationReaperQueue)
        timer.schedule(deadline: DispatchTime.now(), repeating: .seconds(20), leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.pruneExpiredRegistrationsIfRunning()
        }
        registrationReaper = timer
        registrationReaperLock.unlock()
        timer.resume()
    }

    /// Cancels future passes and waits for any already-running pass to finish before returning.
    func stopRegistrationReaper() {
        registrationReaperLock.lock()
        let timer = registrationReaper
        registrationReaper = nil
        registrationReaperLock.unlock()
        guard let timer else { return }
        timer.cancel()
        if DispatchQueue.getSpecific(key: registrationReaperQueueKey) == nil {
            registrationReaperQueue.sync {}
        }
    }

    private func pruneExpiredRegistrationsIfRunning() {
        registrationReaperLock.lock()
        let isRunning = registrationReaper != nil
        registrationReaperLock.unlock()
        guard isRunning else { return }
        try? OperationPromptIPCStore.pruneExpiredRecords()
    }

    func present(_ context: OperationPromptContext) throws {
        let reservation = try OperationPromptIPCStore.reserve(instanceID: instanceID, processID: getpid(),
                                                              context: context)
        do {
            onMain { self.show(context, stackIndex: reservation.slot) }
            guard let panel, panel.isVisible, panel.windowNumber > 0, panel.windowNumber <= Int(UInt32.max) else {
                throw CurtainPrivateFile.error(EIO, path: "operation prompt window")
            }
            try OperationPromptIPCStore.setWindowID(UInt32(panel.windowNumber), for: instanceID)
            startHeartbeat()
        } catch {
            stopHeartbeat()
            try? OperationPromptIPCStore.retire(instanceID)
            onMain { self.hidePromptImmediately() }
            throw error
        }
    }

    func clear() {
        stopHeartbeat()
        try? OperationPromptIPCStore.retire(instanceID)
        onMain { self.hidePromptImmediately() }
    }

    /// Called from the Helper's signal handler before it re-raises the signal. The process is about to exit,
    /// so retiring the private registration is sufficient; the WindowServer closes the process-owned panel.
    func retireRegistrationForExit() {
        stopHeartbeat()
        try? OperationPromptIPCStore.retire(instanceID)
    }

    private func show(_ context: OperationPromptContext, stackIndex: Int) {
        let application = NSApplication.shared
        if application.activationPolicy() == .prohibited {
            _ = application.setActivationPolicy(.accessory)
        }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let headline = String.localizedStringWithFormat(
            String(localized: "%@ is using %@"), context.clientName, context.targetApp
        )
        clientLabel?.stringValue = headline
        clientLabel?.toolTip = headline
        clientLabel?.setAccessibilityLabel(headline)
        let location = context.location == .background
            ? String(localized: "In the background") : String(localized: "On the desktop")
        locationLabel?.stringValue = location
        locationLabel?.toolTip = location
        locationLabel?.setAccessibilityLabel(location)
        position(panel, stackIndex: stackIndex)
        panel.orderFrontRegardless()
        let token = UUID()
        visibilityToken = token
        scheduleAutomaticDismissal(token: token, startedAt: DispatchTime.now().uptimeNanoseconds)
    }

    private func scheduleAutomaticDismissal(token: UUID, startedAt: UInt64) {
        guard visibilityToken == token else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now >= startedAt ? Double(now - startedAt) / 1_000_000_000 : 0
        let delay = OperationPromptTransientVisibilityPolicy.remainingDuration(elapsed: elapsed)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.visibilityToken == token else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = now >= startedAt ? Double(now - startedAt) / 1_000_000_000 : 0
            if OperationPromptTransientVisibilityPolicy.isVisible(elapsed: elapsed) {
                self.scheduleAutomaticDismissal(token: token, startedAt: startedAt)
            } else {
                self.hidePromptImmediately()
            }
        }
    }

    private func hidePromptImmediately() {
        visibilityToken = nil
        panel?.orderOut(nil)
    }

    private func makePanel() -> OperationPromptPanel {
        let frame = CGRect(origin: .zero, size: OperationPromptLayoutPolicy.panelSize)
        var styleMask: NSWindow.StyleMask = [.borderless]
        if OperationPromptWindowPolicy.usesNonactivatingPanelStyle { styleMask.insert(.nonactivatingPanel) }
        let panel = OperationPromptPanel(contentRect: frame, styleMask: styleMask, backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("mac-control-operation-prompt")
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.96)
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.ignoresMouseEvents = OperationPromptWindowPolicy.ignoresMouseEvents
        panel.acceptsMouseMovedEvents = false
        panel.isMovable = false

        let content = NSView(frame: frame)
        content.autoresizingMask = [.width, .height]
        let headline = NSTextField(labelWithString: "")
        headline.font = .systemFont(ofSize: 11.5, weight: .semibold)
        headline.textColor = .labelColor
        headline.lineBreakMode = .byTruncatingTail
        headline.frame = CGRect(x: 10, y: 21, width: frame.width - 20, height: 15)
        headline.autoresizingMask = [.width]
        let location = NSTextField(labelWithString: "")
        location.font = .systemFont(ofSize: 10.5)
        location.textColor = .secondaryLabelColor
        location.frame = CGRect(x: 10, y: 6, width: frame.width - 20, height: 13)
        location.autoresizingMask = [.width]
        content.addSubview(headline)
        content.addSubview(location)
        panel.contentView = content
        clientLabel = headline
        locationLabel = location
        return panel
    }

    private func position(_ panel: NSWindow, stackIndex: Int) {
        let visible = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        panel.setFrame(OperationPromptLayoutPolicy.frame(in: visible, stackIndex: stackIndex), display: false)
    }

    private func onMain<T>(_ work: () throws -> T) rethrows -> T {
        if Thread.isMainThread { return try work() }
        return try DispatchQueue.main.sync(execute: work)
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            try? OperationPromptIPCStore.refresh(self.instanceID)
        }
        heartbeatLock.lock()
        heartbeat = timer
        heartbeatLock.unlock()
        timer.resume()
    }

    private func stopHeartbeat() {
        heartbeatLock.lock()
        let timer = heartbeat
        heartbeat = nil
        heartbeatLock.unlock()
        timer?.cancel()
    }
}
