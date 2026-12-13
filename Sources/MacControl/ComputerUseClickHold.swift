import CoreFoundation
import Darwin
import Dispatch
import Foundation

enum ComputerUseClickHold {
    static let maximumMilliseconds = 1_000
    static let maximumValidationIntervalMilliseconds = 25
    private static let nanosecondsPerMillisecond: UInt64 = 1_000_000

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
