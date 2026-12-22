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
    /// Orders registration changes, so a delayed retirement cannot remove a newer operation's record.
    private let registrationLock = NSLock()
    private var registrationGeneration: UInt64 = 0
    private var presentedAt: UInt64 = 0
    private var isExiting = false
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
        registrationLock.lock()
        defer { registrationLock.unlock() }
        // The process may still wait to restore windows; a new operation must neither start nor leave a record.
        guard !isExiting else { throw CurtainPrivateFile.error(ECANCELED, path: "operation prompt registration") }
        // Supersedes a retirement still pending from the previous call.
        registrationGeneration &+= 1
        do {
            _ = try OperationPromptIPCStore.reserve(instanceID: instanceID, processID: getpid(), context: context)
        } catch {
            // The previous call's record may still be on display; do not leave it describing a refused operation.
            try? OperationPromptIPCStore.retire(instanceID)
            throw error
        }
        presentedAt = DispatchTime.now().uptimeNanoseconds
        startHeartbeat()
    }

    /// Ends the current operation. Its registration stays until the menu-bar indicator has had time to read it;
    /// a following operation replaces it, and process exit removes it immediately.
    func clear() {
        stopHeartbeat()
        registrationLock.lock()
        let generation = registrationGeneration
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - presentedAt) / 1_000_000_000
        registrationLock.unlock()
        let remaining = OperationPromptIndicatorPolicy.remainingVisibleDuration(elapsed: elapsed)
        guard remaining > 0 else {
            retireRegistration(ifGeneration: generation)
            return
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + remaining) { [weak self] in
            self?.retireRegistration(ifGeneration: generation)
        }
    }

    private func retireRegistration(ifGeneration generation: UInt64) {
        registrationLock.lock()
        defer { registrationLock.unlock() }
        guard registrationGeneration == generation else { return }
        try? OperationPromptIPCStore.retire(instanceID)
    }

    /// Called when the Helper exits, including from its signal handler before it re-raises the signal. The
    /// process is exiting, so the registration is removed at once and clears the app's activity indicator.
    func retireRegistrationForExit() {
        stopHeartbeat()
        registrationLock.lock()
        defer { registrationLock.unlock() }
        isExiting = true
        registrationGeneration &+= 1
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
