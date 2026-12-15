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
