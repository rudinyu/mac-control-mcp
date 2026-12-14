import AppKit
import Combine
import CoreGraphics
import ColorSync
import Foundation

@_silgen_name("MCVirtualDisplayRuntimeAvailable")
private func mcVirtualDisplayRuntimeAvailable() -> Bool

@_silgen_name("MCVirtualDisplayCreate")
private func mcVirtualDisplayCreate(_ width: UInt32, _ height: UInt32,
                                    _ displayID: UnsafeMutablePointer<UInt32>,
                                    _ x: UnsafeMutablePointer<Double>, _ y: UnsafeMutablePointer<Double>,
                                    _ boundsWidth: UnsafeMutablePointer<Double>,
                                    _ boundsHeight: UnsafeMutablePointer<Double>) -> UnsafeMutableRawPointer?

@_silgen_name("MCVirtualDisplayRelease")
private func mcVirtualDisplayRelease(_ handle: UnsafeMutableRawPointer)

@MainActor
final class AgentDisplayCoordinator: ObservableObject {
    static let shared = AgentDisplayCoordinator()

    @Published private(set) var enabled: Bool
    @Published private(set) var records: [AgentDisplayRestoreRecord]
    @Published private(set) var isAvailable: Bool
    @Published private(set) var lastProblem: String?

    private var state: AgentDisplayPlacementState
    private var displayHandle: UnsafeMutableRawPointer?
    private var displayID: UInt32?
    private var displayBounds: AgentDisplayRect?
    private var timer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var hasStarted = false
    private var archiveLoadFailed = false

    private static let displayWidth: UInt32 = 2560
    private static let displayHeight: UInt32 = 1440
    private static let preferenceKey = "agentDisplayPlacementEnabled"

    // Helper discovers this same per-launch ID from CurtainCoordinator's existing private owner
    // publication; sharing it here also makes stale requests from a previous app launch fail closed.
    private var coordinatorID: String { CurtainCoordinator.shared.ipcCoordinatorID }

    private static var archiveURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacControl", isDirectory: true)
            .appendingPathComponent("agent-display-restores.json", isDirectory: false)
    }

    private init() {
        let loaded: AgentDisplayPlacementState?
        do {
            loaded = try AgentDisplayPlacementArchive.load(from: Self.archiveURL)
        } catch {
            loaded = nil
            archiveLoadFailed = true
        }
        var initial = loaded ?? AgentDisplayPlacementState()
        initial.setEnabled(UserDefaults.standard.bool(forKey: Self.preferenceKey))
        initial.markAllRecoverable()
        for id in initial.records.compactMap(\.agentDisplayID) where CGDisplayIsOnline(id) == 0 {
            initial.markAgentDisplayUnavailable(id)
        }
        state = initial
        enabled = initial.enabled
        records = initial.records
        isAvailable = mcVirtualDisplayRuntimeAvailable()
        if archiveLoadFailed {
            lastProblem = String(localized: "Saved agent-display recovery data could not be read. Moving windows is disabled until the local recovery data is repaired.")
            enabled = false
            state.setEnabled(false)
        }
    }

    var hasPendingRestore: Bool { !records.isEmpty }

    func shouldPreventTermination() -> Bool {
        guard hasPendingRestore else { return false }
        lastProblem = String(localized: "Restore all tracked windows before quitting MacControl.")
        return true
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.screenConfigurationChanged() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.consumeRequests() }
        }
        consumeRequests()
    }

    func setEnabled(_ requested: Bool) {
        guard !archiveLoadFailed else {
            enabled = false
            lastProblem = String(localized: "The saved recovery data could not be read, so agent-display placement stays off.")
            return
        }
        state.setEnabled(requested)
        do {
            try persist()
            UserDefaults.standard.set(requested, forKey: Self.preferenceKey)
            enabled = requested
            lastProblem = nil
        } catch {
            state.setEnabled(false)
            enabled = false
            UserDefaults.standard.set(false, forKey: Self.preferenceKey)
            lastProblem = String(localized: "Agent-display placement could not save its local setting, so it stays off.")
        }
    }

    private func consumeRequests() {
        guard hasStarted else { return }
        let requests: [AgentDisplayIPCRequest]
        do {
            requests = try AgentDisplayIPCStore.consumeRequests(coordinatorID: coordinatorID)
        } catch {
            lastProblem = String(localized: "The private agent-display IPC directory could not be read.")
            return
        }
        for request in requests {
            let cancelledBefore = (try? AgentDisplayIPCStore.isCancelled(request.requestID,
                                                                          coordinatorID: coordinatorID)) == true
            let handled = cancelledBefore ? cancelUnappliedRequest(request) : handle(request)
            let cancelledDuringHandling = !cancelledBefore
                && (try? AgentDisplayIPCStore.isCancelled(request.requestID,
                                                          coordinatorID: coordinatorID)) == true
            let response = cancelledDuringHandling ? cancelUnappliedRequest(request) : handled
            do {
                try AgentDisplayIPCStore.writeResponse(response)
            } catch {
                lastProblem = String(localized: "The private agent-display IPC response could not be saved.")
            }
            // Acknowledged cancellations can be removed now. If the marker arrived after this
            // request's final check, Helper will see the response, classify the result as unknown,
            // and clear the marker only after the owner has finished handling the request.
            if cancelledBefore || cancelledDuringHandling {
                try? AgentDisplayIPCStore.clearCancellation(request.requestID)
            }
        }
    }

    private func cancelUnappliedRequest(_ request: AgentDisplayIPCRequest) -> AgentDisplayIPCResponse {
        do {
            switch request.action {
            case .movePrepare:
                if let identity = request.identity,
                   let originalFrame = request.originalFrame,
                   let record = state.records.first(where: {
                       $0.identity == identity && $0.phase == .preparing
                   }) {
                    _ = try state.abortMove(recordID: record.recordID,
                                            observedIdentity: identity,
                                            observedFrame: originalFrame)
                    try persist()
                    releaseDisplayIfUnused()
                }
            case .restorePrepare:
                if let recordID = request.recordID,
                   state.records.first(where: { $0.recordID == recordID })?.phase == .restoring {
                    try state.cancelRestore(recordID: recordID,
                                            preserveRecoveryRequired: request.localRecoveryConfirmed)
                    try persist()
                }
            case .moveConfirm:
                break
            case .restoreConfirm:
                break
            case .list, .moveAbort, .restoreAbort, .restoreCancel:
                break
            }
            return response(request, succeeded: false, errorCode: "request_cancelled")
        } catch {
            return response(request, succeeded: false, errorCode: Self.safeCode(error))
        }
    }

    private func handle(_ request: AgentDisplayIPCRequest) -> AgentDisplayIPCResponse {
        do {
            switch request.action {
            case .list:
                return response(request, succeeded: true, records: state.records)
            case .movePrepare:
                guard let identity = request.identity, let sourceDisplayID = request.sourceDisplayID,
                      let sourceDisplayUUID = request.sourceDisplayUUID,
                      let requestedSourceBounds = request.sourceDisplayBounds,
                      let originalFrame = request.originalFrame else {
                    throw AgentDisplayPlacementError.invalidIdentity
                }
                guard enabled else { throw AgentDisplayPlacementError.disabled }
                guard !archiveLoadFailed else { throw AgentDisplayPlacementError.invalidGeometry }
                guard CGDisplayIsOnline(sourceDisplayID) != 0 else { throw AgentDisplayPlacementError.originalDisplayUnavailable }
                let sourceBounds = AgentDisplayRect(CGDisplayBounds(sourceDisplayID))
                guard agentDisplayUUID(sourceDisplayID) == sourceDisplayUUID,
                      sourceBounds.approximatelyEquals(requestedSourceBounds),
                      originalFrame.isContained(in: sourceBounds) else {
                    throw AgentDisplayPlacementError.invalidGeometry
                }
                var preparing = try state.prepareMove(identity: identity, sourceDisplayID: sourceDisplayID,
                                                      sourceDisplayUUID: sourceDisplayUUID,
                                                      sourceDisplayBounds: sourceBounds,
                                                      originalFrame: originalFrame)
                try persist()
                do {
                    try ensureDisplay()
                    guard let displayID, let displayBounds else { throw AgentDisplayPlacementError.agentDisplayUnavailable }
                    preparing = try state.attachAgentDisplay(recordID: preparing.recordID,
                                                             displayID: displayID,
                                                             displayBounds: displayBounds)
                    try persist()
                } catch {
                    _ = try? state.abortMove(recordID: preparing.recordID, observedIdentity: identity,
                                             observedFrame: originalFrame)
                    try? persist()
                    releaseDisplayIfUnused()
                    throw error
                }
                return response(request, succeeded: true, record: preparing,
                                displayID: displayID, displayBounds: displayBounds,
                                targetFrame: preparing.requestedFrame)
            case .moveConfirm:
                guard let recordID = request.recordID, let identity = request.identity,
                      let observedFrame = request.observedFrame else { throw AgentDisplayPlacementError.invalidIdentity }
                guard let displayID, let displayBounds, CGDisplayIsOnline(displayID) != 0 else {
                    throw AgentDisplayPlacementError.agentDisplayUnavailable
                }
                let parked = try state.confirmMove(recordID: recordID, observedIdentity: identity,
                                                   observedFrame: observedFrame)
                guard parked.agentDisplayID == displayID,
                      AgentDisplayRect(CGDisplayBounds(displayID)).approximatelyEquals(displayBounds) else {
                    state.markAgentDisplayUnavailable(displayID)
                    try persist()
                    throw AgentDisplayPlacementError.agentDisplayUnavailable
                }
                try persist()
                return response(request, succeeded: true, record: parked)
            case .moveAbort:
                guard let recordID = request.recordID else { throw AgentDisplayPlacementError.recordNotFound }
                _ = try state.abortMove(recordID: recordID, observedIdentity: request.identity,
                                        observedFrame: request.observedFrame)
                try persist()
                releaseDisplayIfUnused()
                return response(request, succeeded: true,
                                record: state.records.first(where: { $0.recordID == recordID }))
            case .restorePrepare:
                guard let recordID = request.recordID, let identity = request.identity,
                      let currentFrame = request.currentFrame else { throw AgentDisplayPlacementError.invalidIdentity }
                guard let existing = state.records.first(where: { $0.recordID == recordID }),
                      originalDisplayIsAvailable(existing,
                                                 allowChangedBounds: request.localRecoveryConfirmed) else {
                    throw AgentDisplayPlacementError.originalDisplayUnavailable
                }
                if request.localRecoveryConfirmed,
                   existing.phase == .preparing || existing.phase == .restoring {
                    try state.markRecoveryRequired(recordID: recordID)
                }
                let availableIDs = onlineDisplayIDs()
                let record = try state.prepareRestore(identity: identity, currentFrame: currentFrame,
                                                      availableDisplayIDs: availableIDs,
                                                      localRecoveryConfirmed: request.localRecoveryConfirmed)
                guard record.recordID == recordID else { throw AgentDisplayPlacementError.recordNotFound }
                try persist()
                return response(request, succeeded: true, record: record, targetFrame: record.originalFrame)
            case .restoreConfirm:
                guard let recordID = request.recordID, let identity = request.identity,
                      let observedFrame = request.observedFrame else { throw AgentDisplayPlacementError.invalidIdentity }
                guard let record = state.records.first(where: { $0.recordID == recordID }),
                      originalDisplayIsAvailable(record,
                                                 allowChangedBounds: request.localRecoveryConfirmed) else {
                    throw AgentDisplayPlacementError.originalDisplayUnavailable
                }
                var completedState = state
                let empty = try completedState.confirmRestore(recordID: recordID,
                                                              observedIdentity: identity,
                                                              observedFrame: observedFrame)
                try persist(completedState)
                if empty { releaseDisplayIfUnused() }
                return response(request, succeeded: true,
                                record: state.records.first(where: { $0.recordID == recordID }))
            case .restoreAbort:
                guard let recordID = request.recordID else { throw AgentDisplayPlacementError.recordNotFound }
                try state.failRestore(recordID: recordID)
                try persist()
                return response(request, succeeded: true,
                                record: state.records.first(where: { $0.recordID == recordID }))
            case .restoreCancel:
                guard let recordID = request.recordID else { throw AgentDisplayPlacementError.recordNotFound }
                try state.cancelRestore(recordID: recordID,
                                        preserveRecoveryRequired: request.localRecoveryConfirmed)
                try persist()
                return response(request, succeeded: true,
                                record: state.records.first(where: { $0.recordID == recordID }))
            }
        } catch {
            lastProblem = Self.safeCode(error)
            return response(request, succeeded: false, errorCode: Self.safeCode(error))
        }
    }

    private func response(_ request: AgentDisplayIPCRequest, succeeded: Bool, errorCode: String? = nil,
                          record: AgentDisplayRestoreRecord? = nil,
                          records: [AgentDisplayRestoreRecord] = [], displayID: UInt32? = nil,
                          displayBounds: AgentDisplayRect? = nil,
                          targetFrame: AgentDisplayRect? = nil) -> AgentDisplayIPCResponse {
        AgentDisplayIPCResponse(requestID: request.requestID, coordinatorID: coordinatorID,
                                succeeded: succeeded, errorCode: errorCode,
                                enabled: enabled, record: record, records: records,
                                displayID: displayID, displayBounds: displayBounds,
                                targetFrame: targetFrame)
    }

    private func ensureDisplay() throws {
        if let displayHandle, let displayID, let displayBounds {
            guard CGDisplayIsOnline(displayID) != 0,
                  AgentDisplayRect(CGDisplayBounds(displayID)).approximatelyEquals(displayBounds) else {
                state.markAgentDisplayUnavailable(displayID)
                try persist()
                throw AgentDisplayPlacementError.agentDisplayUnavailable
            }
            _ = displayHandle
            return
        }
        guard mcVirtualDisplayRuntimeAvailable() else { throw AgentDisplayPlacementError.agentDisplayUnavailable }
        var newID: UInt32 = 0
        var x = 0.0
        var y = 0.0
        var width = 0.0
        var height = 0.0
        guard let handle = mcVirtualDisplayCreate(Self.displayWidth, Self.displayHeight,
                                                  &newID, &x, &y, &width, &height) else {
            throw AgentDisplayPlacementError.agentDisplayUnavailable
        }
        let bounds = AgentDisplayRect(x: x, y: y, width: width, height: height)
        guard newID != 0, bounds.isValid, CGDisplayIsOnline(newID) != 0 else {
            mcVirtualDisplayRelease(handle)
            throw AgentDisplayPlacementError.agentDisplayUnavailable
        }
        displayHandle = handle
        displayID = newID
        displayBounds = bounds
        isAvailable = true
    }

    private func releaseDisplayIfUnused() {
        guard state.records.isEmpty, let displayHandle else { return }
        self.displayHandle = nil
        displayID = nil
        displayBounds = nil
        mcVirtualDisplayRelease(displayHandle)
    }

    private func screenConfigurationChanged() {
        guard let displayID, let displayBounds else { return }
        guard CGDisplayIsOnline(displayID) != 0,
              AgentDisplayRect(CGDisplayBounds(displayID)).approximatelyEquals(displayBounds) else {
            state.markAgentDisplayUnavailable(displayID)
            do { try persist() } catch {
                lastProblem = String(localized: "Could not save the local display recovery record.")
            }
            if let displayHandle { mcVirtualDisplayRelease(displayHandle) }
            displayHandle = nil
            self.displayID = nil
            self.displayBounds = nil
            isAvailable = mcVirtualDisplayRuntimeAvailable()
            return
        }
    }

    private func onlineDisplayIDs() -> Set<UInt32> {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return Set(ids.prefix(Int(count)))
    }

    private func agentDisplayUUID(_ displayID: UInt32) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid.takeRetainedValue()) as String
    }

    private func originalDisplayIsAvailable(_ record: AgentDisplayRestoreRecord,
                                            allowChangedBounds: Bool) -> Bool {
        let displayID = record.sourceDisplayID
        guard CGDisplayIsOnline(displayID) != 0,
              let uuid = agentDisplayUUID(displayID) else { return false }
        let bounds = AgentDisplayRect(CGDisplayBounds(displayID))
        return record.matchesOriginalDisplay(id: displayID, uuid: uuid, bounds: bounds,
                                             requireSavedBounds: !allowChangedBounds)
    }

    private func persist() throws {
        try persist(state)
    }

    private func persist(_ nextState: AgentDisplayPlacementState) throws {
        try AgentDisplayPlacementArchive.save(nextState, to: Self.archiveURL)
        state = nextState
        records = nextState.records
        enabled = nextState.enabled
    }

    private static func safeCode(_ error: Error) -> String {
        guard let placementError = error as? AgentDisplayPlacementError else { return "owner_operation_failed" }
        switch placementError {
        case .disabled: return "placement_disabled"
        case .invalidIdentity: return "invalid_identity"
        case .invalidGeometry: return "invalid_geometry"
        case .invalidDisplay: return "invalid_display"
        case .alreadyTracked: return "already_tracked"
        case .capacityExceeded: return "record_limit"
        case .recordNotFound: return "record_not_found"
        case .wrongPhase: return "wrong_phase"
        case .identityChanged: return "identity_changed"
        case .placementNotVerified: return "placement_not_verified"
        case .restoreNotVerified: return "restore_not_verified"
        case .recoveryRequiresLocalConfirmation: return "local_recovery_required"
        case .originalDisplayUnavailable: return "original_display_unavailable"
        case .agentDisplayUnavailable: return "agent_display_unavailable"
        }
    }

    deinit {
        timer?.invalidate()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let displayHandle { mcVirtualDisplayRelease(displayHandle) }
    }
}

private extension AgentDisplayRect {
    init(_ rect: CGRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y),
                  width: Double(rect.size.width), height: Double(rect.size.height))
    }
}
