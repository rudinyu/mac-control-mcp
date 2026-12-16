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
            onMain { self.panel?.orderOut(nil) }
            throw error
        }
    }

    func clear() {
        stopHeartbeat()
        try? OperationPromptIPCStore.retire(instanceID)
        onMain { self.panel?.orderOut(nil) }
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
        locationLabel?.stringValue = context.location == .background
            ? String(localized: "In the background") : String(localized: "On the desktop")
        position(panel, stackIndex: stackIndex)
        panel.orderFrontRegardless()
    }

    private func makePanel() -> OperationPromptPanel {
        let frame = CGRect(x: 0, y: 0, width: 500, height: 64)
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
        let headline = NSTextField(labelWithString: "")
        headline.font = .systemFont(ofSize: 14, weight: .semibold)
        headline.textColor = .labelColor
        headline.lineBreakMode = .byTruncatingTail
        headline.frame = CGRect(x: 16, y: 34, width: 468, height: 18)
        let location = NSTextField(labelWithString: "")
        location.font = .systemFont(ofSize: 12)
        location.textColor = .secondaryLabelColor
        location.frame = CGRect(x: 16, y: 12, width: 468, height: 16)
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
        let frame = panel.frame
        let rowHeight = frame.height + 8
        let rowsPerColumn = max(1, Int((visible.height - 24) / rowHeight))
        let row = max(0, stackIndex) % rowsPerColumn
        let column = max(0, stackIndex) / rowsPerColumn
        panel.setFrameOrigin(CGPoint(x: visible.maxX - frame.width - 16 - CGFloat(column) * (frame.width + 8),
                                     y: visible.maxY - frame.height - 12 - CGFloat(row) * rowHeight))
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
