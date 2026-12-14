import Foundation

@main
struct AgentDisplayIPCAndArchiveTests {
    private struct FixtureCancelled: Error {}

    static func main() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("maccontrol-agent-display-ipc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }

        let coordinatorID = UUID().uuidString
        try CurtainIPCStore.publish(.off, coordinatorID: coordinatorID,
                                    ownerStartedAt: 1_700_000_000, at: base)
        guard let publishedCoordinatorID = try CurtainIPCStore.readPublication(at: base)?.coordinatorID else {
            preconditionFailure("the current app owner publication is available to Helper discovery")
        }
        precondition(publishedCoordinatorID == coordinatorID,
                     "the app's agent-display consumer shares CurtainCoordinator's published per-launch ID")
        let identity = AgentDisplayWindowIdentity(
            process: AgentDisplayProcessIdentity(pid: 1234, startSeconds: 1_700_000_300,
                                                 startMicroseconds: 123_456),
            windowID: 77
        )
        let frame = AgentDisplayRect(x: 20, y: 30, width: 800, height: 600)
        let sourceBounds = AgentDisplayRect(x: 0, y: 0, width: 1440, height: 900)
        let sourceUUID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!.uuidString
        let recoveryRecordID = UUID()
        precondition(AgentDisplayIPCRequest(coordinatorID: coordinatorID, action: .restoreConfirm,
                                            recordID: recoveryRecordID, identity: identity,
                                            observedFrame: frame, localRecoveryConfirmed: true).isWellFormed,
                     "explicit local recovery confirmation carries its source-display recheck mode over IPC")
        precondition(AgentDisplayIPCRequest(coordinatorID: coordinatorID, action: .restoreCancel,
                                            recordID: recoveryRecordID,
                                            localRecoveryConfirmed: true).isWellFormed,
                     "cancelling local recovery preserves the recovery-required state over IPC")
        let request = AgentDisplayIPCRequest(coordinatorID: publishedCoordinatorID, action: .movePrepare,
                                             identity: identity, sourceDisplayID: 1,
                                             sourceDisplayUUID: sourceUUID, sourceDisplayBounds: sourceBounds,
                                             originalFrame: frame)
        try AgentDisplayIPCStore.writeRequest(request, at: base)
        let consumed = try AgentDisplayIPCStore.consumeRequests(coordinatorID: publishedCoordinatorID, at: base)
        precondition(consumed.count == 1 && consumed[0].requestID == request.requestID,
                     "the app consumes the exact one-shot Helper request")
        let secondConsumption = try AgentDisplayIPCStore.consumeRequests(coordinatorID: publishedCoordinatorID, at: base)
        precondition(secondConsumption.isEmpty, "a request cannot be applied twice")

        var state = AgentDisplayPlacementState(enabled: true)
        let preparing = try state.prepareMove(identity: identity, sourceDisplayID: 1,
                                              sourceDisplayUUID: sourceUUID,
                                              sourceDisplayBounds: sourceBounds,
                                              originalFrame: frame)
        let agentBounds = AgentDisplayRect(x: -1200, y: 0, width: 1200, height: 900)
        let displayID: UInt32 = 801
        let attached = try state.attachAgentDisplay(recordID: preparing.recordID, displayID: displayID,
                                                   displayBounds: agentBounds)
        let response = AgentDisplayIPCResponse(requestID: request.requestID, coordinatorID: publishedCoordinatorID,
                                               succeeded: true, enabled: true, record: attached,
                                               displayID: displayID, displayBounds: agentBounds,
                                               targetFrame: attached.requestedFrame)
        try AgentDisplayIPCStore.writeResponse(response, at: base)
        let reply = try AgentDisplayIPCStore.readResponse(requestID: request.requestID,
                                                          coordinatorID: publishedCoordinatorID, at: base)
        precondition(reply?.record == attached && reply?.targetFrame == attached.requestedFrame,
                     "response data preserves the app-owned restore record and verified destination")
        let secondRead = try AgentDisplayIPCStore.readResponse(requestID: request.requestID,
                                                               coordinatorID: publishedCoordinatorID, at: base)
        precondition(secondRead == nil, "a Helper consumes each response once")

        let stale = AgentDisplayIPCRequest(coordinatorID: coordinatorID,
                                           issuedAt: Date().timeIntervalSince1970 - 60,
                                           action: .list)
        try AgentDisplayIPCStore.writeRequest(stale, at: base)
        let expiredConsumption = try AgentDisplayIPCStore.consumeRequests(coordinatorID: coordinatorID, at: base)
        precondition(expiredConsumption.isEmpty, "expired IPC requests are discarded")

        let oldCoordinatorID = coordinatorID
        let currentCoordinatorID = UUID().uuidString
        let staleRequest = AgentDisplayIPCRequest(coordinatorID: oldCoordinatorID, action: .list)
        try AgentDisplayIPCStore.writeRequest(staleRequest, at: base)
        try CurtainIPCStore.publish(.off, coordinatorID: oldCoordinatorID, ownerStartedAt: 1_700_000_000,
                                    at: base)
        let discoveredOwner = try CurtainIPCStore.readPublication(at: base)
        precondition(discoveredOwner?.coordinatorID == oldCoordinatorID,
                     "Helper discovery reads the current app coordinator ID from the existing owner publication")
        try CurtainIPCStore.publish(.off, coordinatorID: currentCoordinatorID, ownerStartedAt: 1_700_000_001,
                                    at: base)
        let afterRestart = try AgentDisplayIPCStore.consumeRequests(coordinatorID: currentCoordinatorID, at: base)
        precondition(afterRestart.isEmpty,
                     "requests queued for a previous app run are discarded after owner restart")

        let staleResponse = AgentDisplayIPCResponse(requestID: staleRequest.requestID,
                                                    coordinatorID: oldCoordinatorID,
                                                    succeeded: true)
        try AgentDisplayIPCStore.writeResponse(staleResponse, at: base)
        do {
            _ = try AgentDisplayIPCStore.readResponse(requestID: staleRequest.requestID,
                                                      coordinatorID: currentCoordinatorID, at: base)
            preconditionFailure("a response from a previous app coordinator must not be accepted")
        } catch {}
        let staleResponseWasRemoved = try AgentDisplayIPCStore.readResponse(requestID: staleRequest.requestID,
                                                                            coordinatorID: oldCoordinatorID, at: base)
        precondition(staleResponseWasRemoved == nil, "a rejected stale response is removed")

        let unclaimedTimeoutRequest = AgentDisplayIPCRequest(coordinatorID: currentCoordinatorID, action: .list)
        do {
            _ = try AgentDisplayIPCStore.send(unclaimedTimeoutRequest, at: base, timeout: 0.1)
            preconditionFailure("an unanswered request must time out")
        } catch let interrupted as AgentDisplayIPCStore.Interrupted {
            precondition(!interrupted.cancelled && !interrupted.requestWasClaimed && interrupted.response == nil,
                         "an unclaimed timeout withdraws the queued request and is safe to retry")
        }
        let afterWithdraw = try AgentDisplayIPCStore.consumeRequests(coordinatorID: currentCoordinatorID, at: base)
        precondition(afterWithdraw.isEmpty, "an unclaimed timed-out request cannot execute later")

        let unclaimedCancellationRequest = AgentDisplayIPCRequest(coordinatorID: currentCoordinatorID, action: .list)
        do {
            _ = try AgentDisplayIPCStore.send(unclaimedCancellationRequest, at: base, timeout: 1,
                                              cancellationCheck: {
                throw FixtureCancelled()
            })
            preconditionFailure("cancellation must interrupt the wait")
        } catch let interrupted as AgentDisplayIPCStore.Interrupted {
            precondition(interrupted.cancelled && !interrupted.requestWasClaimed && interrupted.response == nil,
                         "an unclaimed cancelled request is atomically withdrawn")
        }
        let afterCancellationWithdraw = try AgentDisplayIPCStore.consumeRequests(
            coordinatorID: currentCoordinatorID, at: base
        )
        precondition(afterCancellationWithdraw.isEmpty,
                     "a cancelled request that lost the claim race cannot execute later")

        let claimedCancellationRequest = AgentDisplayIPCRequest(coordinatorID: currentCoordinatorID,
                                                                action: .movePrepare,
                                                                identity: identity,
                                                                sourceDisplayID: 1,
                                                                sourceDisplayUUID: sourceUUID,
                                                                sourceDisplayBounds: sourceBounds,
                                                                originalFrame: frame)
        let ownerClaimed = DispatchSemaphore(value: 0)
        let ownerFinished = DispatchGroup()
        ownerFinished.enter()
        DispatchQueue.global().async {
            ownerClaimed.wait()
            let deadline = DispatchTime.now().uptimeNanoseconds &+ 400_000_000
            var sawCancellation = false
            while DispatchTime.now().uptimeNanoseconds < deadline {
                if (try? AgentDisplayIPCStore.isCancelled(claimedCancellationRequest.requestID,
                                                         coordinatorID: currentCoordinatorID, at: base)) == true {
                    sawCancellation = true
                    break
                }
                usleep(1_000)
            }
            if sawCancellation {
                let cancelledResponse = AgentDisplayIPCResponse(
                    requestID: claimedCancellationRequest.requestID,
                    coordinatorID: currentCoordinatorID,
                    succeeded: false,
                    errorCode: "request_cancelled"
                )
                try? AgentDisplayIPCStore.writeResponse(cancelledResponse, at: base)
            }
            ownerFinished.leave()
        }
        do {
            _ = try AgentDisplayIPCStore.send(claimedCancellationRequest, at: base, timeout: 1,
                                              cancellationCheck: {
                let claimedRequests = try AgentDisplayIPCStore.consumeRequests(
                    coordinatorID: currentCoordinatorID, at: base
                )
                if !claimedRequests.isEmpty { ownerClaimed.signal() }
                throw FixtureCancelled()
            })
            preconditionFailure("cancellation after the owner claims must interrupt the wait")
        } catch let interrupted as AgentDisplayIPCStore.Interrupted {
            precondition(interrupted.cancelled && interrupted.requestWasClaimed,
                         "a cancellation after atomic claim reports an uncertain in-flight request")
            precondition(interrupted.response?.errorCode == "request_cancelled",
                         "the owner acknowledges a marker observed before handling")
        }
        precondition(ownerFinished.wait(timeout: .now() + 1) == .success,
                     "the injected owner completes the cancellation race")
        let cancellationMarkerWasClearedAfterAcknowledgement = try !AgentDisplayIPCStore.isCancelled(
            claimedCancellationRequest.requestID, coordinatorID: currentCoordinatorID, at: base
        )
        precondition(cancellationMarkerWasClearedAfterAcknowledgement,
                     "the helper clears a marker only after consuming the owner's final response")

        let archive = base.appendingPathComponent("agent-display-restores.json", isDirectory: false)
        try AgentDisplayPlacementArchive.save(state, to: archive)
        let restored = try AgentDisplayPlacementArchive.load(from: archive)
        precondition(restored == state, "the app-owned archive round-trips placement state")

        let info = try FileManager.default.attributesOfItem(atPath: archive.path)
        precondition((info[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                     "the app-owned archive has private file permissions")
        print("Agent display IPC and archive tests passed")
    }
}
