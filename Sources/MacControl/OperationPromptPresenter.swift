import Darwin
import Dispatch
import Foundation

/// A live operation registration owned by this Helper process. The MacControl menu-bar indicator reads
/// the shared registry, so the registration stays visible for the full operation without a Helper window.
final class OperationPromptPresenter {
    static let shared = OperationPromptPresenter()
    static var localizedDesktopName: String { String(localized: "Desktop") }
    static var localizedUnknownClientName: String { String(localized: "Unknown MCP client") }

    let instanceID = UUID()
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
        _ = try OperationPromptIPCStore.reserve(instanceID: instanceID, processID: getpid(), context: context)
        startHeartbeat()
    }

    func clear() {
        stopHeartbeat()
        try? OperationPromptIPCStore.retire(instanceID)
    }

    /// Called from the Helper's signal handler before it re-raises the signal. The process is exiting, so
    /// retiring the shared registration is sufficient and clears the app's activity indicator.
    func retireRegistrationForExit() {
        stopHeartbeat()
        try? OperationPromptIPCStore.retire(instanceID)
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
