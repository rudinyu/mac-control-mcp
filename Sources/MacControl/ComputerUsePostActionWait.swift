import CoreFoundation
import Darwin
import Dispatch
import Foundation

enum ComputerUsePostActionWait {
    static let maximumMilliseconds = 5_000
    private static let maximumSleepNanoseconds: UInt64 = 10_000_000

    static func milliseconds(_ raw: Any?) throws -> Int {
        guard let raw else { return 0 }
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue.rounded(.towardZero) == number.doubleValue,
              number.doubleValue >= 0,
              number.doubleValue <= Double(maximumMilliseconds) else {
            throw ToolFailure("wait_after_ms must be an integer from 0 to \(maximumMilliseconds).")
        }
        return number.intValue
    }

    /// Waits after the action's sole event sequence and observes cancellation at short intervals.
    /// This helper never posts input; a caller that has already posted events must report cancellation
    /// as an unknown outcome and must not issue a replacement action.
    static func wait(_ milliseconds: Int, cancellation: Cancellation,
                     nowNanoseconds: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                     sleepNanoseconds: (UInt64) -> Void = defaultSleep) throws {
        guard (0...maximumMilliseconds).contains(milliseconds) else {
            throw ToolFailure("wait_after_ms must be an integer from 0 to \(maximumMilliseconds).")
        }
        guard milliseconds > 0 else { return }

        let start = nowNanoseconds()
        let duration = UInt64(milliseconds) * 1_000_000
        while true {
            try cancellation.check()
            let elapsed = nowNanoseconds() &- start
            if elapsed >= duration { return }
            sleepNanoseconds(min(duration - elapsed, maximumSleepNanoseconds))
        }
    }

    private static func defaultSleep(_ nanoseconds: UInt64) {
        let microseconds = useconds_t(max(1, min((nanoseconds + 999) / 1_000, 10_000)))
        usleep(microseconds)
    }
}
