import Foundation

@main
struct ComputerUseInputHoldTests {
    static func main() throws {
        let omitted = try ComputerUseInputHold.milliseconds(nil)
        precondition(omitted == 0,
                     "an omitted hold_ms must preserve immediate click behavior")
        let minimum = try ComputerUseInputHold.milliseconds(1)
        let maximum = try ComputerUseInputHold.milliseconds(1_000)
        precondition(minimum == 1)
        precondition(maximum == 1_000)

        for invalid: Any in [true, 0, -1, 1_001, 1.5, "10", NSNull()] {
            try rejected { try ComputerUseInputHold.milliseconds(invalid) }
        }
        try rejected { try ComputerUseInputHold.validationIntervals(milliseconds: 0) }
        try rejected { try ComputerUseInputHold.validationIntervals(milliseconds: 1_001) }

        let expectedPlans: [(Int, [Int])] = [
            (1, [1]), (25, [25]), (26, [25, 1]), (1_000, Array(repeating: 25, count: 40))
        ]
        for (milliseconds, expected) in expectedPlans {
            let intervals = try ComputerUseInputHold.validationIntervals(milliseconds: milliseconds)
            precondition(intervals == expected, "hold interval plan must stay bounded and cover its duration")
            precondition(intervals.allSatisfy { (1...25).contains($0) })
            precondition(intervals.reduce(0, +) == milliseconds)
        }

        let immediate = try ComputerUseInputHold.eventPlan(milliseconds: 0,
                                                            downEvent: "down", upEvent: "up")
        precondition(immediate.count == 1 && immediate[0].events == ["down", "up"],
                     "omitted hold_ms must preserve one immediate down/up event group")
        precondition(!immediate[0].beginsHeldInput && !immediate[0].endsHeldInput
                     && immediate[0].releaseHeldInputIfAborted == nil
                     && immediate[0].holdMilliseconds == nil)

        let heldClick = try ComputerUseInputHold.eventPlan(milliseconds: 250,
                                                            downEvent: "mouse-down", upEvent: "mouse-up")
        precondition(heldClick.count == 2 && heldClick[0].events == ["mouse-down"]
                     && heldClick[0].releaseHeldInputIfAborted == "mouse-up"
                     && heldClick[0].holdMilliseconds == 250
                     && heldClick[1].events == ["mouse-up"] && heldClick[1].endsHeldInput,
                     "click hold must retain matching best-effort mouse-up while sharing held-input plan")

        let heldKey = try ComputerUseInputHold.eventPlan(milliseconds: 450,
                                                         downEvent: "key-down", upEvent: "key-up")
        precondition(heldKey.count == 2)
        precondition(heldKey[0].events == ["key-down"] && heldKey[0].beginsHeldInput
                     && !heldKey[0].endsHeldInput && heldKey[0].releaseHeldInputIfAborted == "key-up"
                     && heldKey[0].holdMilliseconds == 450,
                     "held key plan must post only key-down before validation wait")
        precondition(heldKey[1].events == ["key-up"] && !heldKey[1].beginsHeldInput
                     && heldKey[1].endsHeldInput && heldKey[1].releaseHeldInputIfAborted == nil
                     && heldKey[1].holdMilliseconds == nil,
                     "held key plan must put key-up in a separate ending group")
        try rejected { try ComputerUseInputHold.eventPlan(milliseconds: 1_001,
                                                           downEvent: "d", upEvent: "u") }

        var clock: UInt64 = 50
        var validationCount = 0
        var sleepIntervals: [UInt64] = []
        try ComputerUseInputHold.wait(61, nowNanoseconds: { clock }, validate: {
            validationCount += 1
            clock += 1_000_000 // Safety-check time counts against the hold deadline.
        }, sleepNanoseconds: { interval in
            sleepIntervals.append(interval)
            clock += interval
        })
        precondition(clock &- 50 <= 61_000_000,
                     "validation overhead must consume the fixed hold deadline")
        precondition(sleepIntervals.allSatisfy { $0 <= 25_000_000 },
                     "each sleep must be no longer than one validation interval")
        precondition(validationCount >= 2, "safety validation must repeat during a hold")

        var maximumClock: UInt64 = 0
        var maximumSleeps: [UInt64] = []
        try ComputerUseInputHold.wait(1_000, nowNanoseconds: { maximumClock }, validate: {},
                                      sleepNanoseconds: { interval in
                                          maximumSleeps.append(interval)
                                          maximumClock += interval
                                      })
        precondition(maximumClock == 1_000_000_000,
                     "a maximum hold must stop at its monotonic one-second deadline")
        precondition(maximumSleeps.count == 40 && maximumSleeps.allSatisfy { $0 == 25_000_000 },
                     "the maximum hold must use forty bounded wait intervals")

        var cancelledClock: UInt64 = 0
        var cancellationObserved = false
        do {
            try ComputerUseInputHold.wait(100, nowNanoseconds: { cancelledClock }, validate: {
                if cancelledClock > 0 { throw TestCancellation.cancelled }
            }, sleepNanoseconds: { interval in cancelledClock += interval })
        } catch TestCancellation.cancelled {
            cancellationObserved = true
        }
        precondition(cancellationObserved, "validation failure must stop the hold loop immediately")

        print("Computer-use input hold tests passed")
    }

    private static func rejected<T>(_ body: () throws -> T) throws {
        do {
            _ = try body()
            preconditionFailure("invalid hold duration was accepted")
        } catch let failure as ToolFailure {
            precondition(failure.kind == .invalidArgs)
        }
    }
}

private enum TestCancellation: Error {
    case cancelled
}
