import Foundation

@main
struct AgentDisplayPlacementTests {
    static func main() throws {
        let nowhere = AgentDisplayRect(x: 0, y: 0, width: 0, height: 0)
        let placed = AgentDisplayRect(x: 1512, y: 0, width: 2560, height: 1440)
        let shifted = AgentDisplayRect(x: 4072, y: 0, width: 2560, height: 1440)
        var readiness = AgentDisplayReadiness()
        precondition(readiness.observe(listed: false, bounds: nowhere) == nil,
                     "a display that macOS does not list yet is not ready")
        precondition(readiness.observe(listed: true, bounds: nowhere) == nil,
                     "a listed display without a size is not ready")
        precondition(readiness.observe(listed: true, bounds: shifted) == nil
                     && readiness.observe(listed: true, bounds: shifted) == nil
                     && readiness.observe(listed: true, bounds: placed) == nil
                     && readiness.observe(listed: true, bounds: placed) == nil,
                     "a position that changed has to settle again")
        precondition(readiness.observe(listed: true, bounds: placed) == placed, "a settled display is ready")
        precondition(readiness.observe(listed: false, bounds: placed) == nil
                     && readiness.observe(listed: true, bounds: placed) == nil,
                     "a display that disappeared has to settle again")
        for broken in [AgentDisplayRect(x: .nan, y: 0, width: 2560, height: 1440),
                       AgentDisplayRect(x: 0, y: .infinity, width: 2560, height: 1440),
                       AgentDisplayRect(x: 0, y: 0, width: .nan, height: 1440),
                       AgentDisplayRect(x: 0, y: 0, width: 2560, height: 0)] {
            var check = AgentDisplayReadiness()
            for _ in 0..<5 {
                precondition(check.observe(listed: true, bounds: broken) == nil, "unusable bounds are never ready")
            }
        }

        let first = UUID(), second = UUID()
        var missing = AgentDisplayMissingWindows()
        precondition(missing.goneRecords([first: .missing, second: .present]).isEmpty
                     && missing.goneRecords([first: .missing, second: .unknown]).isEmpty
                     && missing.goneRecords([first: .missing, second: .present]) == [first],
                     "only a window that stays missing is gone")
        missing = AgentDisplayMissingWindows()
        precondition(missing.goneRecords([first: .missing]).isEmpty && missing.goneRecords([first: .missing]).isEmpty
                     && missing.goneRecords([first: .present]).isEmpty && missing.goneRecords([first: .missing]).isEmpty,
                     "a window that is seen again starts over")
        precondition(missing.goneRecords([second: .processEnded]) == [second], "a window ends with its process")

        precondition(AgentDisplayLocalRestorePreflight.evaluate(accessibilityTrusted: true,
                                                                sessionAvailable: true,
                                                                curtainIsOff: true) == .ready,
                     "local recovery proceeds only after all read-only preflight checks pass")
        precondition(AgentDisplayLocalRestorePreflight.evaluate(accessibilityTrusted: false,
                                                                sessionAvailable: true,
                                                                curtainIsOff: true) == .accessibilityRequired,
                     "missing Accessibility permission fails before an AX request without prompting")
        precondition(AgentDisplayLocalRestorePreflight.evaluate(accessibilityTrusted: true,
                                                                sessionAvailable: false,
                                                                curtainIsOff: true) == .sessionUnavailable,
                     "a locked or unavailable session fails before movement")
        precondition(AgentDisplayLocalRestorePreflight.evaluate(accessibilityTrusted: true,
                                                                sessionAvailable: true,
                                                                curtainIsOff: false) == .curtainUnavailable,
                     "local recovery fails closed while Screen Curtain is active")

        let identity = AgentDisplayWindowIdentity(
            process: AgentDisplayProcessIdentity(pid: 400, startSeconds: 1_700_000_000,
                                                 startMicroseconds: 123_456),
            windowID: 42
        )
        let changedLaunch = AgentDisplayWindowIdentity(
            process: AgentDisplayProcessIdentity(pid: 400, startSeconds: 1_700_000_001,
                                                 startMicroseconds: 123_456),
            windowID: 42
        )
        let source = AgentDisplayRect(x: 20, y: 30, width: 900, height: 600)
        let sourceBounds = AgentDisplayRect(x: 0, y: 0, width: 1440, height: 900)
        let sourceUUID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!.uuidString
        let display = AgentDisplayRect(x: -1200, y: 0, width: 1200, height: 800)
        let originalDisplayID: UInt32 = 1
        let agentDisplayID: UInt32 = 999

        var disabled = AgentDisplayPlacementState()
        do {
            _ = try disabled.prepareMove(identity: identity, sourceDisplayID: originalDisplayID,
                                         sourceDisplayUUID: sourceUUID, sourceDisplayBounds: sourceBounds,
                                         originalFrame: source)
            preconditionFailure("the opt-in must default off")
        } catch AgentDisplayPlacementError.disabled {}

        var state = AgentDisplayPlacementState(enabled: true)
        let preparing = try state.prepareMove(identity: identity, sourceDisplayID: originalDisplayID,
                                              sourceDisplayUUID: sourceUUID, sourceDisplayBounds: sourceBounds,
                                              originalFrame: source)
        precondition(preparing.phase == .preparing && preparing.originalFrame == source,
                     "the original process/window identity and geometry are saved before movement")
        let attached = try state.attachAgentDisplay(recordID: preparing.recordID, displayID: agentDisplayID,
                                                   displayBounds: display)
        let target = attached.requestedFrame!
        precondition(target.width == source.width && target.height == source.height,
                     "placement preserves the original size")
        precondition(target.isContained(in: display), "placement stays within the agent display")

        do {
            _ = try state.confirmMove(recordID: preparing.recordID, observedIdentity: changedLaunch,
                                      observedFrame: target)
            preconditionFailure("a PID reused by a new process must not confirm placement")
        } catch AgentDisplayPlacementError.identityChanged {}
        do {
            _ = try state.confirmMove(recordID: preparing.recordID, observedIdentity: identity,
                                      observedFrame: AgentDisplayRect(x: target.x + 30, y: target.y,
                                                                     width: target.width, height: target.height))
            preconditionFailure("a different observed position must not confirm placement")
        } catch AgentDisplayPlacementError.placementNotVerified {}

        let parked = try state.confirmMove(recordID: preparing.recordID, observedIdentity: identity,
                                           observedFrame: target)
        precondition(parked.phase == .parked && parked.placedFrame == target,
                     "the observed agent placement is the restore guard")
        precondition(parked.matchesOriginalDisplay(id: originalDisplayID, uuid: sourceUUID,
                                                   bounds: sourceBounds, requireSavedBounds: true),
                     "the original display identity and geometry match the saved journal")
        precondition(!parked.matchesOriginalDisplay(id: originalDisplayID, uuid: UUID().uuidString,
                                                    bounds: sourceBounds),
                     "a reused display ID with a different UUID cannot clear the restore journal")
        precondition(!parked.matchesOriginalDisplay(id: originalDisplayID, uuid: sourceUUID,
                                                    bounds: AgentDisplayRect(x: 0, y: 0,
                                                                             width: 700, height: 600)),
                     "the original frame must still fit on the same display before restoration commits")
        let changedBounds = AgentDisplayRect(x: -20, y: 0, width: 1600, height: 900)
        precondition(!parked.matchesOriginalDisplay(id: originalDisplayID, uuid: sourceUUID,
                                                    bounds: changedBounds, requireSavedBounds: true),
                     "automatic restore requires the saved original display bounds")
        precondition(parked.matchesOriginalDisplay(id: originalDisplayID, uuid: sourceUUID,
                                                   bounds: changedBounds),
                     "explicit local recovery may use changed bounds if the original frame still fits")
        do {
            _ = try state.prepareRestore(identity: identity,
                                         currentFrame: AgentDisplayRect(x: target.x + 80, y: target.y,
                                                                       width: target.width, height: target.height),
                                         availableDisplayIDs: [originalDisplayID])
            preconditionFailure("a user-moved window must not be auto-restored")
        } catch AgentDisplayPlacementError.placementNotVerified {}

        let restore = try state.prepareRestore(identity: identity, currentFrame: target,
                                               availableDisplayIDs: [originalDisplayID])
        precondition(restore.phase == .restoring, "restore begins only for the verified parked window")
        do {
            _ = try state.confirmRestore(recordID: restore.recordID, observedIdentity: identity,
                                         observedFrame: target)
            preconditionFailure("restore must be verified against the saved original geometry")
        } catch AgentDisplayPlacementError.restoreNotVerified {}
        precondition(state.records.first?.phase == .recoveryRequired,
                     "unverified restore preserves a local recovery record")
        let persisted = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(AgentDisplayPlacementState.self, from: persisted)
        precondition(decoded == state, "app-owned restore state can round-trip through a durable representation")
        var malformed = try JSONSerialization.jsonObject(with: persisted) as! [String: Any]
        var malformedRecords = malformed["records"] as! [[String: Any]]
        var malformedFrame = malformedRecords[0]["placedFrame"] as! [String: Any]
        malformedFrame["width"] = -1
        malformedRecords[0]["placedFrame"] = malformedFrame
        malformed["records"] = malformedRecords
        do {
            _ = try JSONDecoder().decode(AgentDisplayPlacementState.self,
                                         from: JSONSerialization.data(withJSONObject: malformed))
            preconditionFailure("inconsistent persisted movement geometry must be rejected")
        } catch is DecodingError {}
        do {
            _ = try state.prepareRestore(identity: identity, currentFrame: target,
                                         availableDisplayIDs: [originalDisplayID])
            preconditionFailure("recovery state must require an explicit local confirmation")
        } catch AgentDisplayPlacementError.recoveryRequiresLocalConfirmation {}

        let confirmedRecovery = try state.prepareRestore(identity: identity, currentFrame: target,
                                                         availableDisplayIDs: [originalDisplayID],
                                                         localRecoveryConfirmed: true)
        let complete = try state.confirmRestore(recordID: confirmedRecovery.recordID,
                                                observedIdentity: identity, observedFrame: source)
        precondition(complete && state.records.isEmpty, "verified restoration clears the app-owned record")

        var interruptedRecovery = AgentDisplayPlacementState(enabled: true)
        let incompleteMove = try interruptedRecovery.prepareMove(identity: identity,
                                                                  sourceDisplayID: originalDisplayID,
                                                                  sourceDisplayUUID: sourceUUID,
                                                                  sourceDisplayBounds: sourceBounds,
                                                                  originalFrame: source)
        interruptedRecovery.markAllRecoverable()
        let interruptedRestore = try interruptedRecovery.prepareRestore(
            identity: identity, currentFrame: source, availableDisplayIDs: [originalDisplayID],
            localRecoveryConfirmed: true
        )
        try interruptedRecovery.cancelRestore(recordID: interruptedRestore.recordID,
                                              preserveRecoveryRequired: true)
        guard let retainedRecovery = interruptedRecovery.records.first else {
            preconditionFailure("a cancelled local recovery must retain its app-owned record")
        }
        precondition(retainedRecovery.recordID == incompleteMove.recordID
                        && retainedRecovery.phase == .recoveryRequired && retainedRecovery.isWellFormed,
                     "cancelling recovery for an incomplete move must not create an invalid parked record")
        let interruptedRoundTrip = try JSONDecoder().decode(
            AgentDisplayPlacementState.self, from: JSONEncoder().encode(interruptedRecovery)
        )
        precondition(interruptedRoundTrip == interruptedRecovery,
                     "cancelled incomplete recovery remains readable after an app restart")

        var cancelled = AgentDisplayPlacementState(enabled: true)
        let pending = try cancelled.prepareMove(identity: identity, sourceDisplayID: originalDisplayID,
                                                sourceDisplayUUID: sourceUUID, sourceDisplayBounds: sourceBounds,
                                                originalFrame: source)
        let safelyCancelled = try cancelled.abortMove(recordID: pending.recordID,
                                                      observedIdentity: identity, observedFrame: source)
        precondition(safelyCancelled && cancelled.records.isEmpty,
                     "cancellation before movement removes only the verified untouched record")
        let uncertain = try cancelled.prepareMove(identity: identity, sourceDisplayID: originalDisplayID,
                                                  sourceDisplayUUID: sourceUUID, sourceDisplayBounds: sourceBounds,
                                                  originalFrame: source)
        let requiresRecovery = try cancelled.abortMove(
            recordID: uncertain.recordID, observedIdentity: identity,
            observedFrame: AgentDisplayRect(x: source.x + 20, y: source.y,
                                            width: source.width, height: source.height)
        )
        precondition(!requiresRecovery && cancelled.records.first?.phase == .recoveryRequired,
                     "cancellation after partial movement keeps a recovery record")

        var noOriginalDisplay = AgentDisplayPlacementState(enabled: true)
        let noDisplayRecord = try noOriginalDisplay.prepareMove(identity: identity,
                                                                sourceDisplayID: originalDisplayID,
                                                                sourceDisplayUUID: sourceUUID,
                                                                sourceDisplayBounds: sourceBounds,
                                                                originalFrame: source)
        let noDisplayAttached = try noOriginalDisplay.attachAgentDisplay(recordID: noDisplayRecord.recordID,
                                                                          displayID: agentDisplayID,
                                                                          displayBounds: display)
        _ = try noOriginalDisplay.confirmMove(recordID: noDisplayRecord.recordID, observedIdentity: identity,
                                              observedFrame: noDisplayAttached.requestedFrame!)
        do {
            _ = try noOriginalDisplay.prepareRestore(identity: identity,
                                                     currentFrame: noDisplayAttached.requestedFrame!,
                                                     availableDisplayIDs: [agentDisplayID])
            preconditionFailure("a missing original display must fail closed")
        } catch AgentDisplayPlacementError.originalDisplayUnavailable {}

        precondition(AgentDisplayPlacementState.targetFrame(
            for: AgentDisplayRect(x: 0, y: 0, width: 1300, height: 900), in: display
        ) == nil, "an oversized window is not resized or partially placed")
        precondition(!AgentDisplayRect(x: .infinity, y: 0, width: 20, height: 20).isValid,
                     "non-finite geometry is rejected")

        var bounded = AgentDisplayPlacementState(enabled: true)
        for number in 1...AgentDisplayPlacementState.maximumOutstandingRecords {
            let item = AgentDisplayWindowIdentity(
                process: AgentDisplayProcessIdentity(pid: Int32(500 + number), startSeconds: 1_700_000_100,
                                                     startMicroseconds: Int32(number)),
                windowID: UInt32(1000 + number)
            )
            _ = try bounded.prepareMove(identity: item, sourceDisplayID: originalDisplayID,
                                        sourceDisplayUUID: sourceUUID, sourceDisplayBounds: sourceBounds,
                                        originalFrame: source)
        }
        var duplicateRecordArchive = try JSONSerialization.jsonObject(with: JSONEncoder().encode(bounded)) as! [String: Any]
        var duplicateRecordEntries = duplicateRecordArchive["records"] as! [[String: Any]]
        duplicateRecordEntries[1]["recordID"] = duplicateRecordEntries[0]["recordID"]
        duplicateRecordArchive["records"] = duplicateRecordEntries
        do {
            _ = try JSONDecoder().decode(
                AgentDisplayPlacementState.self,
                from: JSONSerialization.data(withJSONObject: duplicateRecordArchive)
            )
            preconditionFailure("duplicate archive record IDs must fail closed before IPC can select one")
        } catch is DecodingError {}
        let kept = bounded.records.count
        var forgetting = bounded
        precondition(!forgetting.removeRecords([UUID()]) && forgetting.records.count == kept
                     && forgetting.removeRecords([bounded.records[0].recordID]) && forgetting.records.count == kept - 1
                     && !forgetting.records.contains { $0.recordID == bounded.records[0].recordID },
                     "forgetting a closed window leaves the other records")
        do {
            _ = try bounded.prepareMove(identity: AgentDisplayWindowIdentity(
                process: AgentDisplayProcessIdentity(pid: 999, startSeconds: 1_700_000_100,
                                                     startMicroseconds: 999), windowID: 9999),
                                        sourceDisplayID: originalDisplayID,
                                        sourceDisplayUUID: sourceUUID, sourceDisplayBounds: sourceBounds,
                                        originalFrame: source)
            preconditionFailure("restore state must have a fixed upper bound")
        } catch AgentDisplayPlacementError.capacityExceeded {}
        print("Agent display placement tests passed")
    }
}
