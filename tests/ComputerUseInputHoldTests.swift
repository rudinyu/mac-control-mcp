import Foundation
import CoreGraphics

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

        let omittedRepeat = try ComputerUseInputHold.repeatCount(nil)
        let minimumRepeat = try ComputerUseInputHold.repeatCount(1)
        let maximumRepeat = try ComputerUseInputHold.repeatCount(100)
        precondition(omittedRepeat == 1, "an omitted key repeat must preserve one press")
        precondition(minimumRepeat == 1)
        precondition(maximumRepeat == 100)

        for invalid: Any in [true, 0, -1, 1_001, 1.5, "10", NSNull()] {
            try rejected { try ComputerUseInputHold.milliseconds(invalid) }
        }
        for invalid: Any in [true, 0, 101, 1.0, 1.5, "2", NSNull()] {
            try rejected { try ComputerUseInputHold.repeatCount(invalid) }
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

        var singleFactoryCalls = 0
        let repeatedOne = try ComputerUseInputHold.repeatedKeyEventPlan(repeatCount: 1) {
            singleFactoryCalls += 1
            return ("key-down-\(singleFactoryCalls)", "key-up-\(singleFactoryCalls)")
        }
        precondition(singleFactoryCalls == 1 && repeatedOne.count == 1
                     && repeatedOne[0].events == ["key-down-1", "key-up-1"]
                     && !repeatedOne[0].beginsHeldInput && !repeatedOne[0].endsHeldInput,
                     "repeat=1 must remain one immediate down/up pair")
        var maximumFactoryCalls = 0
        let repeatedMaximum = try ComputerUseInputHold.repeatedKeyEventPlan(repeatCount: 100) {
            maximumFactoryCalls += 1
            return ("key-down-\(maximumFactoryCalls)", "key-up-\(maximumFactoryCalls)")
        }
        precondition(maximumFactoryCalls == 100 && repeatedMaximum.count == 100
                     && repeatedMaximum.enumerated().allSatisfy { index, group in
                         group.events == ["key-down-\(index + 1)", "key-up-\(index + 1)"]
                     }
                     && repeatedMaximum.allSatisfy { !$0.beginsHeldInput && !$0.endsHeldInput },
                     "repeat=100 must build a fresh down/up pair per separately validated group")
        try rejected {
            try ComputerUseInputHold.repeatedKeyEventPlan(
                repeatCount: 0, makeEvents: { ("key-down", "key-up") })
        }
        try rejected {
            try ComputerUseInputHold.repeatedKeyEventPlan(
                repeatCount: 101, makeEvents: { ("key-down", "key-up") })
        }

        let heldClick = try ComputerUseInputHold.eventPlan(milliseconds: 250,
                                                            downEvent: "mouse-down", upEvent: "mouse-up")
        precondition(heldClick.count == 2 && heldClick[0].events == ["mouse-down"]
                     && heldClick[0].releaseHeldInputIfAborted == ["mouse-up"]
                     && heldClick[0].holdMilliseconds == 250
                     && heldClick[1].events == ["mouse-up"] && heldClick[1].endsHeldInput,
                     "click hold must retain matching best-effort mouse-up while sharing held-input plan")

        let heldKey = try ComputerUseInputHold.eventPlan(milliseconds: 450,
                                                         downEvent: "key-down", upEvent: "key-up")
        precondition(heldKey.count == 2)
        precondition(heldKey[0].events == ["key-down"] && heldKey[0].beginsHeldInput
                     && !heldKey[0].endsHeldInput && heldKey[0].releaseHeldInputIfAborted == ["key-up"]
                     && heldKey[0].holdMilliseconds == 450,
                     "held key plan must post only key-down before validation wait")
        precondition(heldKey[1].events == ["key-up"] && !heldKey[1].beginsHeldInput
                     && heldKey[1].endsHeldInput && heldKey[1].releaseHeldInputIfAborted == nil
                     && heldKey[1].holdMilliseconds == nil,
                     "held key plan must put key-up in a separate ending group")
        try rejected { try ComputerUseInputHold.eventPlan(milliseconds: 1_001,
                                                           downEvent: "d", upEvent: "u") }

        let commandFlag = CGEventFlags.maskCommand.rawValue
        let shiftFlag = CGEventFlags.maskShift.rawValue
        let chordFlags = commandFlag | shiftFlag
        let testFlags: [String: UInt64] = [
            "cmd": commandFlag,
            "shift": shiftFlag,
            "alt": CGEventFlags.maskAlternate.rawValue,
            "ctrl": CGEventFlags.maskControl.rawValue
        ]
        let heldChord = try ComputerUseInputHold.keyChordEventPlan(keyCode: 6,
                                                                   modifiers: ["shift", "cmd"],
                                                                   modifierFlagValues: testFlags,
                                                                   milliseconds: 250)
        precondition(heldChord.count == 3)
        precondition(heldChord[0].events == [
            ComputerUsePlannedKeyEvent(keyCode: 55, isKeyDown: true, modifierFlags: commandFlag, isModifier: true),
            ComputerUsePlannedKeyEvent(keyCode: 56, isKeyDown: true, modifierFlags: chordFlags, isModifier: true)
        ], "modifier downs must use canonical order and accumulate the requested flags")
        precondition(heldChord[0].beginsHeldInput && !heldChord[0].endsHeldInput
                     && heldChord[0].releaseHeldInputIfAborted == [
                        ComputerUsePlannedKeyEvent(keyCode: 56, isKeyDown: false, modifierFlags: commandFlag, isModifier: true),
                        ComputerUsePlannedKeyEvent(keyCode: 55, isKeyDown: false, modifierFlags: 0, isModifier: true)
                     ] && heldChord[0].holdMilliseconds == nil,
                     "abort after modifier downs must release all posted modifiers in reverse order")
        precondition(heldChord[1].events == [
            ComputerUsePlannedKeyEvent(keyCode: 6, isKeyDown: true, modifierFlags: chordFlags, isModifier: false)
        ] && heldChord[1].beginsHeldInput && heldChord[1].releaseHeldInputIfAborted == [
            ComputerUsePlannedKeyEvent(keyCode: 6, isKeyDown: false, modifierFlags: chordFlags, isModifier: false),
            ComputerUsePlannedKeyEvent(keyCode: 56, isKeyDown: false, modifierFlags: commandFlag, isModifier: true),
            ComputerUsePlannedKeyEvent(keyCode: 55, isKeyDown: false, modifierFlags: 0, isModifier: true)
        ] && heldChord[1].holdMilliseconds == 250,
                     "the main key must be held with the modifier flags and cleanup must release every key")
        precondition(heldChord[2].events == heldChord[1].releaseHeldInputIfAborted
                     && heldChord[2].endsHeldInput
                     && heldChord[2].releaseHeldInputIfAborted == nil
                     && heldChord[2].events.last?.modifierFlags == 0,
                     "successful chord release must end with no active modifier flags")

        let heldMultiKey = try ComputerUseInputHold.multiKeyChordEventPlan(
            keyCodes: [0, 1, 6], modifiers: ["shift", "cmd"],
            modifierFlagValues: testFlags, milliseconds: 300)
        let multiKeyDowns = [
            ComputerUsePlannedKeyEvent(keyCode: 0, isKeyDown: true, modifierFlags: chordFlags, isModifier: false),
            ComputerUsePlannedKeyEvent(keyCode: 1, isKeyDown: true, modifierFlags: chordFlags, isModifier: false),
            ComputerUsePlannedKeyEvent(keyCode: 6, isKeyDown: true, modifierFlags: chordFlags, isModifier: false)
        ]
        let multiKeyUps = [
            ComputerUsePlannedKeyEvent(keyCode: 6, isKeyDown: false, modifierFlags: chordFlags, isModifier: false),
            ComputerUsePlannedKeyEvent(keyCode: 1, isKeyDown: false, modifierFlags: chordFlags, isModifier: false),
            ComputerUsePlannedKeyEvent(keyCode: 0, isKeyDown: false, modifierFlags: chordFlags, isModifier: false)
        ]
        precondition(heldMultiKey.count == 3
                     && heldMultiKey[0].events.map(\.keyCode) == [55, 56]
                     && heldMultiKey[0].events.allSatisfy(\.isKeyDown)
                     && heldMultiKey[0].events.map(\.modifierFlags) == [commandFlag, chordFlags]
                     && heldMultiKey[1].events == multiKeyDowns
                     && heldMultiKey[1].holdMilliseconds == 300
                     && heldMultiKey[2].events.map(\.keyCode) == [6, 1, 0, 56, 55],
                     "multi-key chord downs preserve key order after canonical modifier downs")
        let multiModifierUps = [
            ComputerUsePlannedKeyEvent(keyCode: 56, isKeyDown: false, modifierFlags: commandFlag, isModifier: true),
            ComputerUsePlannedKeyEvent(keyCode: 55, isKeyDown: false, modifierFlags: 0, isModifier: true)
        ]
        precondition(heldMultiKey[1].releaseHeldInputIfAborted == multiKeyUps + multiModifierUps
                     && heldMultiKey[2].events == multiKeyUps + multiModifierUps
                     && heldMultiKey[2].endsHeldInput
                     && heldMultiKey[2].events.last?.modifierFlags == 0,
                     "success and abort release ordinary keys in reverse order before modifiers in reverse order")
        let heldMultiKeyWithoutModifiers = try ComputerUseInputHold.multiKeyChordEventPlan(
            keyCodes: [0, 1], modifiers: [], modifierFlagValues: testFlags, milliseconds: 1_000)
        precondition(heldMultiKeyWithoutModifiers.count == 2
                     && heldMultiKeyWithoutModifiers[0].events.map(\.keyCode) == [0, 1]
                     && heldMultiKeyWithoutModifiers[0].events.allSatisfy { $0.modifierFlags == 0 }
                     && heldMultiKeyWithoutModifiers[0].releaseHeldInputIfAborted?.map(\.keyCode) == [1, 0]
                     && heldMultiKeyWithoutModifiers[0].holdMilliseconds == 1_000,
                     "multi-key holds without modifiers must still release every key in reverse order")
        let invalidCodes: [[UInt16]] = [[], [0], [0, 0], [0, 1, 2, 3, 4], [0, 55]]
        for invalidCodes in invalidCodes {
            try rejected {
                try ComputerUseInputHold.multiKeyChordEventPlan(
                    keyCodes: invalidCodes, modifiers: [], modifierFlagValues: testFlags, milliseconds: 100)
            }
        }
        try rejected {
            try ComputerUseInputHold.multiKeyChordEventPlan(
                keyCodes: [0, 1], modifiers: ["cmd", "cmd"],
                modifierFlagValues: testFlags, milliseconds: 100)
        }
        try rejected {
            try ComputerUseInputHold.multiKeyChordEventPlan(
                keyCodes: [0, 1], modifiers: ["capslock"],
                modifierFlagValues: testFlags, milliseconds: 100)
        }
        for name in ["enter", "return", "tab", "escape", "esc", " Enter "] {
            precondition(!ComputerUseKeyboardReadiness.next(after: "key", current: true, keyNames: [name]),
                         "a key that submits or moves field focus invalidates keyboard_ready")
        }
        precondition(!ComputerUseKeyboardReadiness.next(after: "key", current: true,
                                                        keyNames: ["a", "return", "b"]),
                     "a multi-key chord containing Return invalidates keyboard_ready")
        precondition(ComputerUseKeyboardReadiness.next(after: "key", current: true,
                                                       keyNames: ["a", "b"])
                     && ComputerUseKeyboardReadiness.next(after: "scroll", current: true),
                     "ordinary keys and non-invalidating actions preserve readiness")
        precondition(!ComputerUseKeyboardReadiness.next(after: "middle_click", current: true),
                     "middle click does not establish keyboard readiness")
        precondition(ComputerUseKeyboardReadiness.next(after: "click", current: false)
                     && !ComputerUseKeyboardReadiness.next(after: "drag", current: true),
                     "click establishes readiness while a drag clears it")
        precondition(ComputerUseKeyboardReadiness.next(after: "triple_click", current: false),
                     "triple click establishes keyboard readiness like a left click")
        let allModifierFlags = [commandFlag, shiftFlag,
                                CGEventFlags.maskAlternate.rawValue,
                                CGEventFlags.maskControl.rawValue]
        let allFlags = allModifierFlags.reduce(UInt64(0)) { $0 | $1 }
        let allModifierChord = try ComputerUseInputHold.keyChordEventPlan(
            keyCode: 6, modifiers: ["ctrl", "alt", "shift", "cmd"],
            modifierFlagValues: testFlags, milliseconds: 25)
        precondition(allModifierChord[0].events.map(\.keyCode) == [55, 56, 58, 59]
                     && allModifierChord[0].events.map(\.modifierFlags) == [
                        allModifierFlags[0], allModifierFlags[0] | allModifierFlags[1],
                        allModifierFlags[0] | allModifierFlags[1] | allModifierFlags[2],
                        allFlags
                     ] && allModifierChord[1].events[0].modifierFlags == allFlags,
                     "cmd/shift/alt/ctrl must map to their CGEventFlags and compose on the held key")
        var successfulChordClock: UInt64 = 0
        try ComputerUseInputHold.wait(250, nowNanoseconds: { successfulChordClock }, validate: {},
                                      sleepNanoseconds: { successfulChordClock += $0 })
        precondition(successfulChordClock == 250_000_000,
                     "a successful modifier chord must wait for the requested bounded duration before release")

        let abortEvents = heldChord[1].releaseHeldInputIfAborted ?? []
        for abort in [TestHoldAbort.cancelled, .deadline] {
            var abortClock: UInt64 = 0
            var checks = 0
            var posted = heldChord[0].events + heldChord[1].events
            do {
                try ComputerUseInputHold.wait(250, nowNanoseconds: { abortClock }, validate: {
                    checks += 1
                    if checks == 2 { throw abort }
                }, sleepNanoseconds: { abortClock += $0 })
                preconditionFailure("an aborting hold validation must stop the chord")
            } catch let observed as TestHoldAbort {
                precondition(observed == abort)
            }
            posted += abortEvents
            precondition(Array(posted.suffix(3)) == [
                ComputerUsePlannedKeyEvent(keyCode: 6, isKeyDown: false, modifierFlags: chordFlags, isModifier: false),
                ComputerUsePlannedKeyEvent(keyCode: 56, isKeyDown: false, modifierFlags: commandFlag, isModifier: true),
                ComputerUsePlannedKeyEvent(keyCode: 55, isKeyDown: false, modifierFlags: 0, isModifier: true)
            ], "cancellation/deadline failure must best-effort release the key and every modifier")
        }
        try rejected {
            try ComputerUseInputHold.keyChordEventPlan(keyCode: 6, modifiers: ["cmd", "cmd"],
                                                       modifierFlagValues: testFlags, milliseconds: 250)
        }
        try rejected {
            try ComputerUseInputHold.keyChordEventPlan(keyCode: 6, modifiers: ["capslock"],
                                                       modifierFlagValues: testFlags, milliseconds: 250)
        }
        try rejected {
            try ComputerUseInputHold.keyChordEventPlan(keyCode: 6, modifiers: ["cmd"],
                                                       modifierFlagValues: [:], milliseconds: 250)
        }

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

private enum TestHoldAbort: Error, Equatable {
    case cancelled
    case deadline
}
