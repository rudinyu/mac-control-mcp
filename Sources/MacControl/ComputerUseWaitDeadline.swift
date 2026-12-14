import Foundation

/// Monotonic deadline shared by the region wait loop and its bounded capture worker.
struct ComputerUseWaitDeadline: Equatable {
    let uptimeNanoseconds: UInt64

    func remainingNanoseconds(at now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64? {
        guard now < uptimeNanoseconds else { return nil }
        return uptimeNanoseconds - now
    }

    func check(at now: UInt64 = DispatchTime.now().uptimeNanoseconds,
               message: String = "The bounded computer-use wait expired; no screenshot token was issued.") throws {
        guard remainingNanoseconds(at: now) != nil else {
            throw ToolFailure(message, .timeout)
        }
    }
}

/// The final, stateful token write happens only after all response encoding has completed.
/// Keeping this gate tiny makes the deadline/cancellation check immediately precede publication.
enum ComputerUseWaitTokenCommit {
    static func perform(validate: () throws -> Void,
                        issue: () -> Void,
                        rollback: () -> Void,
                        shouldIssue: Bool = true) throws {
        try validate()
        guard shouldIssue else { return }
        issue()
        do {
            try validate()
        } catch {
            rollback()
            throw error
        }
    }
}

/// Waits for a nonblocking shared-lock attempt against the same monotonic deadline as the action.
/// The injected clock and pause make queue accounting deterministic in offline tests.
enum ComputerUseWaitDeadlineLock {
    static func acquire(deadline: ComputerUseWaitDeadline,
                        cancellation: Cancellation,
                        now: () -> UInt64,
                        tryLock: () throws -> Bool,
                        unlock: () -> Void,
                        pause: (UInt64) -> Void) throws -> Bool {
        while true {
            try cancellation.check()
            guard deadline.remainingNanoseconds(at: now()) != nil else { return false }
            if try tryLock() {
                do {
                    try cancellation.check()
                    try deadline.check(at: now(), message: "The region pixel stability wait expired while waiting for the shared input lock; no screenshot token was issued.")
                    return true
                } catch {
                    unlock()
                    throw error
                }
            }
            guard let remaining = deadline.remainingNanoseconds(at: now()) else { return false }
            pause(min(25_000_000, remaining))
        }
    }
}

/// Invalidates only the screenshot token named by a failed region-wait request.
enum ComputerUseWaitQueuedToken {
    @discardableResult
    static func expireIfMatching(requestedID: String?, currentID: String?, expire: () -> Void) -> Bool {
        guard let requestedID, !requestedID.isEmpty, currentID == requestedID else { return false }
        expire()
        return true
    }
}
