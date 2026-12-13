import CoreFoundation
import Darwin
import Dispatch
import Foundation

struct ComputerUseInputHoldEventGroupPlan<Event> {
    let events: [Event]
    let beginsHeldInput: Bool
    let endsHeldInput: Bool
    let releaseHeldInputIfAborted: [Event]?
    let holdMilliseconds: Int?
}

struct ComputerUsePlannedKeyEvent: Equatable {
    let keyCode: UInt16
    let isKeyDown: Bool
    let modifierFlags: UInt64
    let isModifier: Bool
}

enum ComputerUseInputHold {
    static let maximumMilliseconds = 1_000
    static let maximumValidationIntervalMilliseconds = 25
    static let maximumRepeatCount = 100
    private static let nanosecondsPerMillisecond: UInt64 = 1_000_000
    private static let modifierOrder = ["cmd", "shift", "alt", "ctrl"]
    private static let modifierKeyCodes: [String: UInt16] = [
        "cmd": 55, "shift": 56, "alt": 58, "ctrl": 59
    ]

    static func milliseconds(_ raw: Any?) throws -> Int {
        guard let raw else { return 0 }
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw ToolFailure("hold_ms must be an integer from 1 to \(maximumMilliseconds).")
        }
        let value = number.doubleValue
        guard value.isFinite, value.rounded(.towardZero) == value,
              value >= 1, value <= Double(maximumMilliseconds) else {
            throw ToolFailure("hold_ms must be an integer from 1 to \(maximumMilliseconds).")
        }
        return Int(value)
    }

    /// Splits a bounded hold into validation intervals no longer than 25 ms.
    static func validationIntervals(milliseconds: Int) throws -> [Int] {
        guard (1...maximumMilliseconds).contains(milliseconds) else {
            throw ToolFailure("hold_ms must be an integer from 1 to \(maximumMilliseconds).")
        }
        var remaining = milliseconds
        var intervals: [Int] = []
        while remaining > 0 {
            let interval = min(remaining, maximumValidationIntervalMilliseconds)
            intervals.append(interval)
            remaining -= interval
        }
        return intervals
    }

    /// Keeps the immediate event pair intact unless a bounded hold was requested.
    /// A held input uses separate down and up groups so the dispatcher can validate
    /// during the hold and release the matching event if validation fails.
    static func eventPlan<Event>(milliseconds: Int, downEvent: Event, upEvent: Event) throws
        -> [ComputerUseInputHoldEventGroupPlan<Event>] {
        guard (0...maximumMilliseconds).contains(milliseconds) else {
            throw ToolFailure("hold_ms must be omitted or an integer from 1 to \(maximumMilliseconds).")
        }
        guard milliseconds > 0 else {
            return [ComputerUseInputHoldEventGroupPlan(events: [downEvent, upEvent],
                                                       beginsHeldInput: false,
                                                       endsHeldInput: false,
                                                       releaseHeldInputIfAborted: nil,
                                                       holdMilliseconds: nil)]
        }
        return [
            ComputerUseInputHoldEventGroupPlan(events: [downEvent],
                                               beginsHeldInput: true,
                                               endsHeldInput: false,
                                               releaseHeldInputIfAborted: [upEvent],
                                               holdMilliseconds: milliseconds),
            ComputerUseInputHoldEventGroupPlan(events: [upEvent],
                                               beginsHeldInput: false,
                                               endsHeldInput: true,
                                               releaseHeldInputIfAborted: nil,
                                               holdMilliseconds: nil)
        ]
    }

    /// Parses the optional key repeat count without accepting booleans or floating-point JSON numbers.
    static func repeatCount(_ raw: Any?) throws -> Int {
        guard let raw else { return 1 }
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw ToolFailure("repeat must be an integer from 1 to \(maximumRepeatCount).")
        }
        let numberType = String(cString: number.objCType)
        guard ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(numberType) else {
            throw ToolFailure("repeat must be an integer from 1 to \(maximumRepeatCount).")
        }
        let value = number.doubleValue
        guard value.isFinite, value.rounded(.towardZero) == value,
              (1...Double(maximumRepeatCount)).contains(value) else {
            throw ToolFailure("repeat must be an integer from 1 to \(maximumRepeatCount).")
        }
        return Int(value)
    }

    /// Makes one separately validated down/up group for each key press in a bounded repeat action.
    static func repeatedKeyEventPlan<Event>(repeatCount: Int, makeEvents: () throws -> (Event, Event)) throws
        -> [ComputerUseInputHoldEventGroupPlan<Event>] {
        guard (1...maximumRepeatCount).contains(repeatCount) else {
            throw ToolFailure("repeat must be an integer from 1 to \(maximumRepeatCount).")
        }
        return try (0..<repeatCount).map { _ in
            let (downEvent, upEvent) = try makeEvents()
            return ComputerUseInputHoldEventGroupPlan(events: [downEvent, upEvent],
                                                      beginsHeldInput: false,
                                                      endsHeldInput: false,
                                                      releaseHeldInputIfAborted: nil,
                                                      holdMilliseconds: nil)
        }
    }

    /// Builds a physical modifier chord around one key for a bounded hold.
    /// The caller supplies platform modifier flag values so this pure plan can be tested offline.
    static func keyChordEventPlan(keyCode: UInt16, modifiers: [String],
                                  modifierFlagValues: [String: UInt64], milliseconds: Int) throws
        -> [ComputerUseInputHoldEventGroupPlan<ComputerUsePlannedKeyEvent>] {
        guard (1...maximumMilliseconds).contains(milliseconds) else {
            throw ToolFailure("hold_ms must be an integer from 1 to \(maximumMilliseconds).")
        }
        guard !modifiers.isEmpty,
              modifiers.count == Set(modifiers).count,
              modifiers.allSatisfy({ modifierKeyCodes[$0] != nil && modifierFlagValues[$0] != nil && modifierFlagValues[$0] != 0 }) else {
            throw ToolFailure("A held key chord requires unique modifiers from cmd, shift, alt, and ctrl.")
        }

        let modifierNames = modifierOrder.filter(Set(modifiers).contains)
        let chordFlags = modifierNames.reduce(UInt64(0)) { $0 | modifierFlagValues[$1]! }
        var activeFlags: UInt64 = 0
        let modifierDownEvents = modifierNames.map { name -> ComputerUsePlannedKeyEvent in
            activeFlags |= modifierFlagValues[name]!
            return ComputerUsePlannedKeyEvent(keyCode: modifierKeyCodes[name]!, isKeyDown: true,
                                              modifierFlags: activeFlags, isModifier: true)
        }

        activeFlags = chordFlags
        let modifierUpEvents = modifierNames.reversed().map { name -> ComputerUsePlannedKeyEvent in
            activeFlags &= ~modifierFlagValues[name]!
            return ComputerUsePlannedKeyEvent(keyCode: modifierKeyCodes[name]!, isKeyDown: false,
                                              modifierFlags: activeFlags, isModifier: true)
        }
        let keyDown = ComputerUsePlannedKeyEvent(keyCode: keyCode, isKeyDown: true,
                                                modifierFlags: chordFlags, isModifier: false)
        let keyUp = ComputerUsePlannedKeyEvent(keyCode: keyCode, isKeyDown: false,
                                              modifierFlags: chordFlags, isModifier: false)

        return [
            ComputerUseInputHoldEventGroupPlan(events: modifierDownEvents,
                                               beginsHeldInput: true,
                                               endsHeldInput: false,
                                               releaseHeldInputIfAborted: modifierUpEvents,
                                               holdMilliseconds: nil),
            ComputerUseInputHoldEventGroupPlan(events: [keyDown],
                                               beginsHeldInput: true,
                                               endsHeldInput: false,
                                               releaseHeldInputIfAborted: [keyUp] + modifierUpEvents,
                                               holdMilliseconds: milliseconds),
            ComputerUseInputHoldEventGroupPlan(events: [keyUp] + modifierUpEvents,
                                               beginsHeldInput: false,
                                               endsHeldInput: true,
                                               releaseHeldInputIfAborted: nil,
                                               holdMilliseconds: nil)
        ]
    }

    /// Builds a held chord from two to four ordinary keys, optionally surrounded by
    /// physical modifiers. Ordinary key order is preserved on key-down and reversed
    /// on key-up; modifier ordering remains canonical and cleanup mirrors that order.
    static func multiKeyChordEventPlan(keyCodes: [UInt16], modifiers: [String],
                                       modifierFlagValues: [String: UInt64], milliseconds: Int) throws
        -> [ComputerUseInputHoldEventGroupPlan<ComputerUsePlannedKeyEvent>] {
        guard (1...maximumMilliseconds).contains(milliseconds) else {
            throw ToolFailure("hold_ms must be an integer from 1 to \(maximumMilliseconds).")
        }
        let modifierCodes = Set(modifierKeyCodes.values)
        guard (2...4).contains(keyCodes.count),
              keyCodes.count == Set(keyCodes).count,
              keyCodes.allSatisfy({ !modifierCodes.contains($0) }),
              modifiers.count <= modifierOrder.count,
              modifiers.count == Set(modifiers).count,
              modifiers.allSatisfy({ modifierKeyCodes[$0] != nil
                  && modifierFlagValues[$0] != nil && modifierFlagValues[$0] != 0 }) else {
            throw ToolFailure("A held multi-key chord requires 2–4 unique ordinary keys and unique modifiers from cmd, shift, alt, and ctrl.")
        }

        let modifierNames = modifierOrder.filter(Set(modifiers).contains)
        let chordFlags = modifierNames.reduce(UInt64(0)) { $0 | modifierFlagValues[$1]! }
        var activeFlags: UInt64 = 0
        let modifierDownEvents = modifierNames.map { name -> ComputerUsePlannedKeyEvent in
            activeFlags |= modifierFlagValues[name]!
            return ComputerUsePlannedKeyEvent(keyCode: modifierKeyCodes[name]!, isKeyDown: true,
                                              modifierFlags: activeFlags, isModifier: true)
        }
        let modifierUpEvents = modifierNames.reversed().map { name -> ComputerUsePlannedKeyEvent in
            activeFlags &= ~modifierFlagValues[name]!
            return ComputerUsePlannedKeyEvent(keyCode: modifierKeyCodes[name]!, isKeyDown: false,
                                              modifierFlags: activeFlags, isModifier: true)
        }
        let ordinaryDownEvents = keyCodes.map {
            ComputerUsePlannedKeyEvent(keyCode: $0, isKeyDown: true,
                                       modifierFlags: chordFlags, isModifier: false)
        }
        let ordinaryUpEvents = keyCodes.reversed().map {
            ComputerUsePlannedKeyEvent(keyCode: $0, isKeyDown: false,
                                       modifierFlags: chordFlags, isModifier: false)
        }

        var groups: [ComputerUseInputHoldEventGroupPlan<ComputerUsePlannedKeyEvent>] = []
        if !modifierDownEvents.isEmpty {
            groups.append(ComputerUseInputHoldEventGroupPlan(
                events: modifierDownEvents, beginsHeldInput: true, endsHeldInput: false,
                releaseHeldInputIfAborted: modifierUpEvents, holdMilliseconds: nil))
        }
        groups.append(ComputerUseInputHoldEventGroupPlan(
            events: ordinaryDownEvents, beginsHeldInput: true, endsHeldInput: false,
            releaseHeldInputIfAborted: ordinaryUpEvents + modifierUpEvents,
            holdMilliseconds: milliseconds))
        groups.append(ComputerUseInputHoldEventGroupPlan(
            events: ordinaryUpEvents + modifierUpEvents, beginsHeldInput: false, endsHeldInput: true,
            releaseHeldInputIfAborted: nil, holdMilliseconds: nil))
        return groups
    }

    /// Waits against a monotonic deadline, revalidating before every bounded sleep.
    /// A slow synchronous safety check consumes the same deadline rather than extending it.
    static func wait(_ milliseconds: Int,
                     nowNanoseconds: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                     validate: () throws -> Void,
                     sleepNanoseconds: (UInt64) -> Void = defaultSleep) throws {
        let intervals = try validationIntervals(milliseconds: milliseconds)
        let start = nowNanoseconds()
        let duration = UInt64(milliseconds) * nanosecondsPerMillisecond
        var intervalIndex = 0

        while true {
            let timeBeforeValidation = nowNanoseconds() &- start
            guard timeBeforeValidation < duration else { return }
            try validate()
            let elapsed = nowNanoseconds() &- start
            guard elapsed < duration else { return }

            let intervalMilliseconds: Int
            if intervalIndex < intervals.count {
                intervalMilliseconds = intervals[intervalIndex]
                intervalIndex += 1
            } else {
                intervalMilliseconds = maximumValidationIntervalMilliseconds
            }
            let remaining = duration - elapsed
            let interval = UInt64(intervalMilliseconds) * nanosecondsPerMillisecond
            sleepNanoseconds(min(remaining, interval))
        }
    }

    private static func defaultSleep(_ nanoseconds: UInt64) {
        let microseconds = useconds_t(max(1, min((nanoseconds + 999) / 1_000, 25_000)))
        usleep(microseconds)
    }
}

enum ComputerUseKeyboardReadiness {
    private static let keysRequiringFreshFieldSelection: Set<String> = ["enter", "return", "tab", "escape", "esc"]

    static func next(after action: String, current: Bool, keyNames: [String] = []) -> Bool {
        switch action {
        case "click", "double_click", "triple_click":
            return true
        case "right_click", "middle_click", "drag":
            return false
        case "key":
            return current && !keyNames.contains {
                keysRequiringFreshFieldSelection.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
        default:
            return current
        }
    }
}
