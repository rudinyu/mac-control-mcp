import Darwin
import Foundation

@main
private enum AppAccessPolicyQueuedRevocationTests {
    private static var failures = 0

    private struct QueuedRequestResult {
        let queuedBehindCurrentOwner: Bool
        let acquiredAfterRelease: Bool
        let policyReadWhileHoldingLock: Bool
        let policyAllowsMutation: Bool
        let dispatchCount: Int
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-control-policy-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let targetBundleID = "com.example.queued-target"
        let controlBundleID = "com.example.allowed-control"
        let initialPolicy = try AppAccessPolicy(grantsByBundleIdentifier: [
            targetBundleID: allowedGrants,
            controlBundleID: allowedGrants
        ])
        try AppAccessPolicyStore.save(initialPolicy, at: root)

        let initialState = AppAccessPolicyStore.load(at: root)
        let mutationOperations = AppAccessPolicyEnforcement.requiredComputerUseOperations(
            action: "click", background: true) ?? []
        check("background computer-use click maps to observation plus background input",
              mutationOperations == [.observation, .backgroundInput])
        check("both synthetic apps begin with allowed mutation grants",
              allowsMutation(initialState, bundleIdentifier: targetBundleID, operations: mutationOperations) &&
                allowsMutation(initialState, bundleIdentifier: controlBundleID, operations: mutationOperations))

        let revokedPolicy = try AppAccessPolicyEditor.updating(
            policy: initialPolicy, bundleIdentifier: targetBundleID,
            operation: .backgroundInput, allowed: false)
        let revokedResult = try runQueuedMutation(
            bundleIdentifier: targetBundleID, operations: mutationOperations, at: root,
            whileRequestQueued: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
        check("mutation is queued behind the actual shared input lock", revokedResult.queuedBehindCurrentOwner)
        check("queued mutation acquires the lock after the current lock owner releases it",
              revokedResult.acquiredAfterRelease)
        check("updated policy is loaded while the queued request holds the lock",
              revokedResult.policyReadWhileHoldingLock)
        check("queued mutation reads the revoked grant and does not dispatch",
              !revokedResult.policyAllowsMutation && revokedResult.dispatchCount == 0)

        let allowedControlResult = try runQueuedMutation(
            bundleIdentifier: controlBundleID, operations: mutationOperations, at: root,
            whileRequestQueued: {})
        check("allowed-grant control also queues and acquires the shared lock",
              allowedControlResult.queuedBehindCurrentOwner && allowedControlResult.acquiredAfterRelease &&
                allowedControlResult.policyReadWhileHoldingLock)
        check("unchanged allowed grant dispatches exactly once",
              allowedControlResult.policyAllowsMutation && allowedControlResult.dispatchCount == 1)

        guard failures == 0 else {
            fputs("\(failures) queued app access policy checks failed\n", stderr)
            exit(1)
        }
        print("AppAccessPolicyQueuedRevocationTests: all checks passed")
    }

    private static var allowedGrants: AppAccessPolicyGrants {
        AppAccessPolicyGrants(observation: true, backgroundInput: true, foregroundInput: false)
    }

    private static func allowsMutation(_ state: AppAccessPolicyStoreState,
                                       bundleIdentifier: String,
                                       operations: [AppAccessPolicyOperation]) -> Bool {
        AppAccessPolicyEnforcement.allows(
            state, bundleIdentifier: bundleIdentifier,
            operations: operations)
    }

    private static func runQueuedMutation(bundleIdentifier: String,
                                          operations: [AppAccessPolicyOperation],
                                          at root: URL,
                                          whileRequestQueued: () throws -> Void) throws -> QueuedRequestResult {
        let lockName = "app-access-queued-\(UUID().uuidString)"
        let currentOwnerLock = SharedLock(lockName)
        let queuedRequestLock = SharedLock(lockName)
        let cancellation = Cancellation()
        defer {
            currentOwnerLock.unlock()
            queuedRequestLock.unlock()
        }

        guard try currentOwnerLock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }
        let queuedBehindCurrentOwner = try !queuedRequestLock.tryLock()
        guard queuedBehindCurrentOwner else {
            queuedRequestLock.unlock()
            throw TestFailure.requestWasNotQueued
        }

        // The caller may atomically revoke a grant while this request is waiting for the lock.
        try whileRequestQueued()
        currentOwnerLock.unlock()

        let acquiredAfterRelease = try queuedRequestLock.lock(timeout: 1, cancellation: cancellation)
        guard acquiredAfterRelease else { throw TestFailure.queuedRequestDidNotAcquireLock }

        let policyReadWhileHoldingLock = queuedRequestLock.isHeld
        let state = AppAccessPolicyStore.load(at: root)
        let policyAllowsMutation = allowsMutation(state, bundleIdentifier: bundleIdentifier,
                                                   operations: operations)
        var dispatchCount = 0
        if policyReadWhileHoldingLock && policyAllowsMutation { dispatchCount += 1 }
        queuedRequestLock.unlock()

        return QueuedRequestResult(queuedBehindCurrentOwner: queuedBehindCurrentOwner,
                                   acquiredAfterRelease: acquiredAfterRelease,
                                   policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                   policyAllowsMutation: policyAllowsMutation,
                                   dispatchCount: dispatchCount)
    }

    private enum TestFailure: Error {
        case couldNotAcquireCurrentOwnerLock
        case requestWasNotQueued
        case queuedRequestDidNotAcquireLock
    }

    private static func check(_ name: String, _ condition: Bool) {
        guard condition else {
            failures += 1
            fputs("FAIL: \(name)\n", stderr)
            return
        }
        print("ok: \(name)")
    }
}
