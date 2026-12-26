import Foundation

@main
struct ComputerUsePostActionWaitTests {
    static func main() throws {
        let defaultMilliseconds = try ComputerUsePostActionWait.milliseconds(nil)
        let zeroMilliseconds = try ComputerUsePostActionWait.milliseconds(0)
        let maximumMilliseconds = try ComputerUsePostActionWait.milliseconds(5_000)
        precondition(defaultMilliseconds == 0)
        precondition(zeroMilliseconds == 0)
        precondition(maximumMilliseconds == 5_000)

        for invalid: Any in [true, -1, 5_001, 1.5, "10", NSNull()] {
            try rejected { try ComputerUsePostActionWait.milliseconds(invalid) }
        }

        let noWaitCancellation = Cancellation()
        var zeroWaitSleeps = 0
        try ComputerUsePostActionWait.wait(0, cancellation: noWaitCancellation,
                                           nowNanoseconds: { 0 },
                                           sleepNanoseconds: { _ in zeroWaitSleeps += 1 })
        precondition(zeroWaitSleeps == 0, "the default zero delay must not sleep")

        var clock: UInt64 = 100
        var intervals: [UInt64] = []
        try ComputerUsePostActionWait.wait(25, cancellation: Cancellation(),
                                           nowNanoseconds: { clock },
                                           sleepNanoseconds: { interval in
                                               intervals.append(interval)
                                               clock += interval
                                           })
        precondition(intervals == [10_000_000, 10_000_000, 5_000_000],
                     "the wait should cover the requested delay in cancellable short intervals")

        let cancelled = Cancellation()
        var cancellationObserved = false
        do {
            try ComputerUsePostActionWait.wait(20, cancellation: cancelled,
                                               nowNanoseconds: { 0 },
                                               sleepNanoseconds: { _ in cancelled.cancel() })
        } catch is CancelledError {
            cancellationObserved = true
        }
        precondition(cancellationObserved, "cancellation during the delay must stop before capture")

        let stopped = Cancellation()
        var stopObserved = false
        do {
            try ComputerUsePostActionWait.wait(5_000, cancellation: stopped, nowNanoseconds: { 0 },
                                               sleepNanoseconds: { _ in stopped.stopCheck = { throw ToolFailure("stopped", .setup) } })
        } catch let failure as ToolFailure {
            stopObserved = failure.kind == .setup
        }
        precondition(stopObserved, "the user's stop during the delay must end it")

        var elapsed: UInt64 = 0
        var rechecks: [UInt64] = []
        try ComputerUsePostActionWait.wait(250, cancellation: Cancellation(), nowNanoseconds: { elapsed },
                                           sleepNanoseconds: { elapsed += $0 },
                                           recheck: { rechecks.append(elapsed) })
        precondition(rechecks == [0, 100_000_000, 200_000_000], "the grant should be rechecked every 100 ms")

        elapsed = 0
        var revocationObserved = false
        do {
            try ComputerUsePostActionWait.wait(5_000, cancellation: Cancellation(), nowNanoseconds: { elapsed },
                                               sleepNanoseconds: { elapsed += $0 },
                                               recheck: {
                                                   if elapsed >= 1_000_000_000 { throw ToolFailure("revoked", .permissionDenied) }
                                               })
        } catch let failure as ToolFailure {
            revocationObserved = failure.kind == .permissionDenied
        }
        precondition(revocationObserved && elapsed <= 1_100_000_000, "a revoked grant must end the delay early")

        print("Computer-use post-action wait tests passed")
    }

    private static func rejected(_ body: () throws -> Int) throws {
        do {
            _ = try body()
            preconditionFailure("invalid wait_after_ms value was accepted")
        } catch let failure as ToolFailure {
            precondition(failure.kind == .invalidArgs)
        }
    }
}
