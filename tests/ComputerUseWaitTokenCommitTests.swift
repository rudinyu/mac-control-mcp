import Foundation

@main
private enum ComputerUseWaitTokenCommitTests {
    static func main() {
        testExpiredPayloadIsNeverCommitted()
        testDeadlineDuringCommitRollsBackToken()
        testCancellationDuringCommitRollsBackToken()
        testNoTokenRevalidatesWithoutRegistryCommit()
        testValidCommitKeepsToken()
        testSharedLockQueueUsesWaitDeadline()
        testLateLockAcquisitionIsReleased()
        testActualQueuedTimeoutExpiresOnlyMatchingToken()
        testActualQueuedCancellationExpiresOnlyMatchingToken()
        print("ComputerUseWaitTokenCommitTests: all checks passed")
    }

    private static func testExpiredPayloadIsNeverCommitted() {
        let deadline = ComputerUseWaitDeadline(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        let cancellation = Cancellation()
        var token: String?
        do {
            try ComputerUseWaitTokenCommit.perform(validate: {
                try cancellation.check()
                try deadline.check(message: "late finalization")
            }, issue: {
                token = "prepared-token"
            }, rollback: {
                token = nil
            })
            preconditionFailure("an expired prepared payload must not commit a screenshot token")
        } catch let failure as ToolFailure {
            precondition(failure.kind == .timeout)
        } catch {
            preconditionFailure("deadline expiry must preserve timeout semantics")
        }
        precondition(token == nil, "deadline expiry before commit must leave no token")
    }

    private static func testDeadlineDuringCommitRollsBackToken() {
        var validationCount = 0
        var token: String?
        do {
            try ComputerUseWaitTokenCommit.perform(validate: {
                validationCount += 1
                if validationCount == 2 {
                    throw ToolFailure("deadline expired during token commit", .timeout)
                }
            }, issue: {
                token = "prepared-token"
            }, rollback: {
                token = nil
            })
            preconditionFailure("a deadline that expires during commit must fail")
        } catch let failure as ToolFailure {
            precondition(failure.kind == .timeout)
        } catch {
            preconditionFailure("late finalization must preserve timeout semantics")
        }
        precondition(validationCount == 2, "the gate must revalidate after the token write")
        precondition(token == nil, "a late commit must roll the screenshot token back")
    }

    private static func testCancellationDuringCommitRollsBackToken() {
        var validationCount = 0
        var token: String?
        do {
            try ComputerUseWaitTokenCommit.perform(validate: {
                validationCount += 1
                if validationCount == 2 { throw CancelledError() }
            }, issue: {
                token = "prepared-token"
            }, rollback: {
                token = nil
            })
            preconditionFailure("cancellation during commit must fail")
        } catch is CancelledError {
            // Expected: the just-installed token is removed before returning cancellation.
        } catch {
            preconditionFailure("late cancellation must preserve cancellation semantics")
        }
        precondition(token == nil, "cancellation must not leave a screenshot token in session state")
    }

    private static func testNoTokenRevalidatesWithoutRegistryCommit() {
        let cancellation = Cancellation()
        var validationCount = 0
        var token: String?
        do {
            try ComputerUseWaitTokenCommit.perform(validate: {
                validationCount += 1
                try cancellation.check()
            }, issue: {
                token = "unexpected-token"
            }, rollback: {
                token = nil
            }, shouldIssue: false)
        } catch {
            preconditionFailure("a screenshot with no issueable token should still return its response")
        }
        precondition(validationCount == 1, "the no-token path must recheck cancellation before returning")
        precondition(token == nil, "the no-token path must skip registry commit")

        var deadlineIssueAttempted = false
        do {
            try ComputerUseWaitTokenCommit.perform(validate: {
                throw ToolFailure("region wait expired before no-token response", .timeout)
            }, issue: {
                deadlineIssueAttempted = true
            }, rollback: {}, shouldIssue: false)
            preconditionFailure("an expired deadline must prevent returning a no-token response")
        } catch let failure as ToolFailure {
            precondition(failure.kind == .timeout)
        } catch {
            preconditionFailure("deadline failure must preserve timeout semantics")
        }
        precondition(!deadlineIssueAttempted, "an expired no-token response must never commit")
    }

    private static func testValidCommitKeepsToken() {
        var validations = 0
        var token: String?
        do {
            try ComputerUseWaitTokenCommit.perform(validate: {
                validations += 1
            }, issue: {
                token = "prepared-token"
            }, rollback: {
                token = nil
            })
        } catch {
            preconditionFailure("a valid finalization must commit")
        }
        precondition(validations == 2)
        precondition(token == "prepared-token")
    }

    private static func testSharedLockQueueUsesWaitDeadline() {
        var now: UInt64 = 100
        var attempts = 0
        let acquired = try? ComputerUseWaitDeadlineLock.acquire(
            deadline: ComputerUseWaitDeadline(uptimeNanoseconds: 150),
            cancellation: Cancellation(), now: { now },
            tryLock: { attempts += 1; return false }, unlock: {},
            pause: { now += $0 })
        precondition(acquired == false, "waiting for the shared lock must consume the action deadline")
        precondition(now == 150 && attempts == 1,
                     "the same monotonic deadline must stop lock polling before capture begins")

        now = 100
        attempts = 0
        let acquiredAfterQueue = try? ComputerUseWaitDeadlineLock.acquire(
            deadline: ComputerUseWaitDeadline(uptimeNanoseconds: 150),
            cancellation: Cancellation(), now: { now },
            tryLock: { attempts += 1; return attempts == 2 }, unlock: {},
            pause: { now += min(20, $0) })
        precondition(acquiredAfterQueue == true && now == 120,
                     "a lock acquired after queueing must retain the original remaining budget")
    }

    private static func testLateLockAcquisitionIsReleased() {
        var now: UInt64 = 149
        var lockHeld = false
        do {
            _ = try ComputerUseWaitDeadlineLock.acquire(
                deadline: ComputerUseWaitDeadline(uptimeNanoseconds: 150),
                cancellation: Cancellation(), now: { now },
                tryLock: { now = 150; lockHeld = true; return true },
                unlock: { lockHeld = false }, pause: { _ in })
            preconditionFailure("a lock acquired at the deadline must not start region capture")
        } catch let failure as ToolFailure {
            precondition(failure.kind == .timeout)
        } catch {
            preconditionFailure("late lock acquisition must preserve timeout semantics")
        }
        precondition(!lockHeld, "a lock acquired after expiry must be released immediately")
    }

    private static func testActualQueuedTimeoutExpiresOnlyMatchingToken() {
        let lockName = "region-wait-queued-timeout-\(UUID().uuidString)"
        let holder = SharedLock(lockName)
        let waiter = SharedLock(lockName)
        do {
            let acquired = try holder.tryLock()
            precondition(acquired, "the test must hold the shared lock before queueing")
        } catch {
            preconditionFailure("could not prepare the actual shared-lock queue test")
        }
        defer { holder.unlock() }

        var tokenID: String? = "queued-target-token"
        let now = DispatchTime.now().uptimeNanoseconds
        let result: Bool
        do {
            result = try ComputerUseWaitDeadlineLock.acquire(
                deadline: ComputerUseWaitDeadline(uptimeNanoseconds: now + 40_000_000),
                cancellation: Cancellation(), now: { DispatchTime.now().uptimeNanoseconds },
                tryLock: { try waiter.tryLock() }, unlock: { waiter.unlock() },
                pause: { usleep(useconds_t(max(1, $0 / 1_000))) })
        } catch {
            preconditionFailure("a normal lock queue expiry must return false")
        }
        precondition(!result, "a held shared lock must time out against the wait_region deadline")

        let expired = ComputerUseWaitQueuedToken.expireIfMatching(
            requestedID: "queued-target-token", currentID: tokenID) { tokenID = nil }
        precondition(expired && tokenID == nil,
                     "a failed wait_region must consume its matching screenshot token")

        tokenID = "replacement-session-token"
        let expiredReplacement = ComputerUseWaitQueuedToken.expireIfMatching(
            requestedID: "queued-target-token", currentID: tokenID) { tokenID = nil }
        precondition(!expiredReplacement && tokenID == "replacement-session-token",
                     "a queued failure must not invalidate a different current session token")
    }

    private static func testActualQueuedCancellationExpiresOnlyMatchingToken() {
        let lockName = "region-wait-queued-cancel-\(UUID().uuidString)"
        let holder = SharedLock(lockName)
        let waiter = SharedLock(lockName)
        do {
            let acquired = try holder.tryLock()
            precondition(acquired, "the test must hold the shared lock before cancellation")
        } catch {
            preconditionFailure("could not prepare the actual cancellation queue test")
        }
        defer { holder.unlock() }

        let cancellation = Cancellation()
        var tokenID: String? = "cancelled-target-token"
        do {
            _ = try ComputerUseWaitDeadlineLock.acquire(
                deadline: ComputerUseWaitDeadline(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds + 1_000_000_000),
                cancellation: cancellation, now: { DispatchTime.now().uptimeNanoseconds },
                tryLock: { try waiter.tryLock() }, unlock: { waiter.unlock() },
                pause: { _ in cancellation.cancel() })
            preconditionFailure("a canceled queued wait must not acquire the lock")
        } catch is CancelledError {
            let expired = ComputerUseWaitQueuedToken.expireIfMatching(
                requestedID: "cancelled-target-token", currentID: tokenID) { tokenID = nil }
            precondition(expired && tokenID == nil,
                         "cancellation while queued must consume its matching screenshot token")
        } catch {
            preconditionFailure("canceled lock waiting must preserve cancellation semantics")
        }
    }
}
