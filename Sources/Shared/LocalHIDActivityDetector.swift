import Foundation

enum LocalHIDKeyboardEventKind: CaseIterable, Equatable {
    case keyDown
    case flagsChanged
}

struct LocalHIDActivitySample: Equatable {
    let keyboardAge: TimeInterval
    let mouseAge: TimeInterval

    static func minimumKeyboardAge(reading ageFor: (LocalHIDKeyboardEventKind) -> TimeInterval) -> TimeInterval {
        let ages = LocalHIDKeyboardEventKind.allCases.map(ageFor)
        guard ages.allSatisfy({ ($0.isFinite && $0 >= 0) || $0 == .infinity }) else { return .nan }
        return ages.min() ?? .nan
    }
}

enum LocalHIDActivityDetection: Equatable {
    case noActivity
    case keyboardActivity
    case mouseActivity
    case unavailable
}

/// Compares HID event ages against a baseline without inspecting event contents.
struct LocalHIDActivityDetector {
    // HID event ages and system uptime are read sequentially; ignore small sampling skew.
    private static let samplingTolerance: TimeInterval = 0.01

    private struct Baseline {
        let sample: LocalHIDActivitySample
        let uptime: TimeInterval
    }

    private enum AgeChange {
        case unchanged
        case activity
        case unavailable
    }

    private var baseline: Baseline?

    /// Sets a fresh baseline. Positive infinity means no event has been observed for that category.
    mutating func start(sample: LocalHIDActivitySample, at uptime: TimeInterval) -> Bool {
        guard Self.isValid(sample), Self.isValidUptime(uptime) else {
            baseline = nil
            return false
        }
        baseline = Baseline(sample: sample, uptime: uptime)
        return true
    }

    /// Returns activity only when an age reset proves an event newer than the stored baseline.
    mutating func observe(sample: LocalHIDActivitySample, at uptime: TimeInterval) -> LocalHIDActivityDetection {
        guard let baseline,
              Self.isValid(sample),
              Self.isValidUptime(uptime),
              uptime >= baseline.uptime
        else {
            self.baseline = nil
            return .unavailable
        }

        let elapsed = uptime - baseline.uptime
        guard elapsed.isFinite else {
            self.baseline = nil
            return .unavailable
        }

        let keyboard = Self.compare(
            currentAge: sample.keyboardAge,
            baselineAge: baseline.sample.keyboardAge,
            elapsed: elapsed
        )
        let mouse = Self.compare(
            currentAge: sample.mouseAge,
            baselineAge: baseline.sample.mouseAge,
            elapsed: elapsed
        )

        if keyboard == .activity { return .keyboardActivity }
        if mouse == .activity { return .mouseActivity }
        guard keyboard == .unchanged, mouse == .unchanged else {
            self.baseline = nil
            return .unavailable
        }

        // Advance the reference only after a clean no-activity observation to limit clock drift.
        self.baseline = Baseline(sample: sample, uptime: uptime)
        return .noActivity
    }

    /// Whether an event of this age is newer than the current baseline. Unknown ages count as activity.
    func isNewerThanBaseline(age: TimeInterval, at uptime: TimeInterval) -> Bool {
        guard let baseline, Self.isValidAge(age), Self.isValidUptime(uptime), uptime >= baseline.uptime else { return true }
        return age < uptime - baseline.uptime - Self.samplingTolerance
    }

    private static func compare(
        currentAge: TimeInterval,
        baselineAge: TimeInterval,
        elapsed: TimeInterval
    ) -> AgeChange {
        if baselineAge == .infinity {
            return currentAge.isFinite ? .activity : .unchanged
        }
        guard currentAge.isFinite else { return .unavailable }
        let expectedAge = baselineAge + elapsed
        guard expectedAge.isFinite else { return .unavailable }
        return expectedAge - currentAge > samplingTolerance ? .activity : .unchanged
    }

    private static func isValid(_ sample: LocalHIDActivitySample) -> Bool {
        isValidAge(sample.keyboardAge) && isValidAge(sample.mouseAge)
    }

    private static func isValidAge(_ age: TimeInterval) -> Bool {
        (age.isFinite && age >= 0) || age == .infinity
    }

    private static func isValidUptime(_ uptime: TimeInterval) -> Bool {
        uptime.isFinite && uptime >= 0
    }
}

/// The modifier keys held now, reduced to what the Screen Curtain shortcut needs.
struct CurtainShortcutModifiers: Equatable {
    var control = false
    var option = false
    var command = false
    var shift = false

    var isShortcut: Bool { control && command && !option && !shift }
    var isEmpty: Bool { !control && !option && !command && !shift }
}

/// Lets a person cover the displays with Control-Command-B without that key press pausing the agents
/// the curtain is meant to hide. Only that shortcut while the curtain is off is let through: the mouse, any other
/// key, modifiers that do not become the shortcut in time, and the shortcut that uncovers the displays all pause.
struct CurtainShortcutActivityPolicy {
    static let formingLimit: TimeInterval = 1
    static let releaseLimit: TimeInterval = 2
    /// macOS reports the time of local input in steps of half a second, so the shortcut's own key press and release can
    /// look up to that much newer than they are. The modifiers held now are reported at once.
    static let reportingStep: TimeInterval = 0.5
    /// Room for one more check of local input, which runs every quarter second.
    static let checkMargin: TimeInterval = 0.35

    enum Decision: Equatable {
        case pause
        /// The shortcut may still be on its way; check again at the next poll.
        case wait
        /// The activity was the shortcut; continue from a fresh baseline.
        case accept
    }

    private var formingSince: TimeInterval?
    private var acceptedAt: TimeInterval?
    /// When the shortcut's modifiers were first seen released.
    private var releasedAt: TimeInterval?

    /// The system reported the shortcut and it is about to turn the curtain on.
    mutating func shortcutPressed(at uptime: TimeInterval) {
        formingSince = nil
        acceptedAt = uptime
        releasedAt = nil
    }

    mutating func reset() {
        formingSince = nil
        acceptedAt = nil
        releasedAt = nil
    }

    /// Call when a poll finds no new activity.
    mutating func noActivity(modifiers: CurtainShortcutModifiers, at uptime: TimeInterval) {
        formingSince = nil
        guard let acceptedAt else { return }
        // The release itself may still be on its way.
        if modifiers.isEmpty, releasedAt == nil { releasedAt = uptime }
        if modifiers.isEmpty, uptime - acceptedAt > Self.releaseLimit { reset() }
    }

    /// Call when a poll finds activity newer than the baseline. `keyDownAge` is how long ago macOS says the last key
    /// was pressed.
    mutating func decide(curtainIsOff: Bool, keyDown: Bool, keyDownAge: TimeInterval = 0, mouse: Bool,
                         modifiers: CurtainShortcutModifiers, at uptime: TimeInterval) -> Decision {
        guard !mouse, !modifiers.shift else { return pause() }
        let isShortcutKey = acceptedAt.map { uptime - keyDownAge <= $0 + Self.reportingStep } ?? false
        guard !keyDown || modifiers.isShortcut || isShortcutKey else { return pause() }
        if let acceptedAt {
            // Releasing the keys is part of the same press.
            guard uptime >= acceptedAt, uptime - acceptedAt <= Self.releaseLimit else { return pause() }
            if modifiers.isEmpty, releasedAt == nil { releasedAt = uptime }
            if let releasedAt {
                // Pressed again, or too late to be the release.
                guard modifiers.isEmpty, uptime - releasedAt <= Self.reportingStep + Self.checkMargin else { return pause() }
            }
            return .accept
        }
        guard curtainIsOff, !modifiers.isEmpty else { return pause() }
        let since = formingSince ?? uptime
        guard uptime >= since, uptime - since <= Self.formingLimit else { return pause() }
        formingSince = since
        return .wait
    }

    private mutating func pause() -> Decision {
        reset()
        return .pause
    }
}
