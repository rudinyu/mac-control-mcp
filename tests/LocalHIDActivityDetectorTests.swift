import Foundation

@main
struct LocalHIDActivityDetectorTests {
    private static var failures: [String] = []

    static func main() {
        staleStartupActivityDoesNotPause()
        newKeyboardActivityIsDetected()
        flagsChangedAgeContributesToKeyboardActivity()
        newMouseActivityIsDetected()
        noActivityAndRepeatedPollingRemainQuiet()
        smallSamplingDriftDoesNotPause()
        firstObservedActivityAfterAnEmptyBaselineIsDetected()
        invalidSamplesFailClosedUntilReinitialized()

        if failures.isEmpty {
            print("LocalHIDActivityDetectorTests: all checks passed")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
    }

    private static func staleStartupActivityDoesNotPause() {
        var detector = LocalHIDActivityDetector()
        let startup = LocalHIDActivitySample(keyboardAge: 0.2, mouseAge: 0.4)
        check("startup baseline is accepted", detector.start(sample: startup, at: 10))
        check(
            "pre-start keyboard and mouse events age normally without pausing",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: 0.45, mouseAge: 0.65),
                at: 10.25
            ) == .noActivity
        )
    }

    private static func newKeyboardActivityIsDetected() {
        var detector = LocalHIDActivityDetector()
        check(
            "keyboard baseline is accepted",
            detector.start(sample: LocalHIDActivitySample(keyboardAge: 1, mouseAge: 3), at: 20)
        )
        check(
            "a keyboard age reset is detected",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: 0.1, mouseAge: 3.5),
                at: 20.5
            ) == .keyboardActivity
        )
    }

    private static func flagsChangedAgeContributesToKeyboardActivity() {
        var readEventKinds: [LocalHIDKeyboardEventKind] = []
        let keyboardAge = LocalHIDActivitySample.minimumKeyboardAge { eventKind in
            readEventKinds.append(eventKind)
            return eventKind == .flagsChanged ? 0.05 : 3
        }
        check("keyboard sampling includes modifier-only flagsChanged events", readEventKinds.contains(.flagsChanged))
        check("a recent flagsChanged age contributes to the keyboard sample", keyboardAge == 0.05)

        var detector = LocalHIDActivityDetector()
        check(
            "modifier-only keyboard baseline is accepted",
            detector.start(sample: LocalHIDActivitySample(keyboardAge: 3, mouseAge: 1), at: 22)
        )
        check(
            "a flagsChanged-only age reset is detected as keyboard activity",
            detector.observe(sample: LocalHIDActivitySample(keyboardAge: keyboardAge, mouseAge: 1.5), at: 22.5)
                == .keyboardActivity
        )
    }

    private static func newMouseActivityIsDetected() {
        var detector = LocalHIDActivityDetector()
        check(
            "mouse baseline is accepted",
            detector.start(sample: LocalHIDActivitySample(keyboardAge: 2, mouseAge: 1), at: 30)
        )
        check(
            "a mouse age reset is detected",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: 2.5, mouseAge: 0.1),
                at: 30.5
            ) == .mouseActivity
        )
    }

    private static func noActivityAndRepeatedPollingRemainQuiet() {
        var detector = LocalHIDActivityDetector()
        check(
            "repeated-poll baseline is accepted",
            detector.start(sample: LocalHIDActivitySample(keyboardAge: 1, mouseAge: 2), at: 40)
        )
        check(
            "first quiet poll advances the baseline",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: 1.25, mouseAge: 2.25),
                at: 40.25
            ) == .noActivity
        )
        check(
            "second quiet poll remains quiet",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: 1.5, mouseAge: 2.5),
                at: 40.5
            ) == .noActivity
        )
    }

    private static func smallSamplingDriftDoesNotPause() {
        var detector = LocalHIDActivityDetector()
        check(
            "sampling-drift baseline is accepted",
            detector.start(sample: LocalHIDActivitySample(keyboardAge: 1, mouseAge: 2), at: 45)
        )
        check(
            "a five-millisecond age deficit stays within sampling tolerance",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: 1.245, mouseAge: 2.25),
                at: 45.25
            ) == .noActivity
        )
    }

    private static func firstObservedActivityAfterAnEmptyBaselineIsDetected() {
        var detector = LocalHIDActivityDetector()
        check(
            "empty HID history is accepted",
            detector.start(
                sample: LocalHIDActivitySample(keyboardAge: .infinity, mouseAge: .infinity),
                at: 50
            )
        )
        check(
            "first keyboard event is detected from an empty history",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: 0.05, mouseAge: .infinity),
                at: 50.05
            ) == .keyboardActivity
        )
    }

    private static func invalidSamplesFailClosedUntilReinitialized() {
        var detector = LocalHIDActivityDetector()
        check(
            "invalid initial sample is rejected",
            !detector.start(sample: LocalHIDActivitySample(keyboardAge: .nan, mouseAge: 0), at: 60)
        )
        check(
            "polling without a valid baseline is unavailable",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: 0.2, mouseAge: 0.2),
                at: 60.2
            ) == .unavailable
        )
        check(
            "valid baseline can be re-established after a sample error",
            detector.start(sample: LocalHIDActivitySample(keyboardAge: 0.2, mouseAge: 0.2), at: 61)
        )
        check(
            "negative age fails closed",
            detector.observe(
                sample: LocalHIDActivitySample(keyboardAge: -1, mouseAge: 0.2),
                at: 61.2
            ) == .unavailable
        )
    }

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
}
