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
        curtainShortcutContinuesAgents()
        lateReportsOfTheShortcutContinueAgents()
        otherInputStillPausesAroundCurtainShortcut()
        baselineComparisonFailsClosed()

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

    private static let shortcut = CurtainShortcutModifiers(control: true, command: true)

    private static func curtainShortcutContinuesAgents() {
        var policy = CurtainShortcutActivityPolicy()
        check("a first modifier waits for the shortcut", policy.decide(
            curtainIsOff: true, keyDown: false, mouse: false,
            modifiers: CurtainShortcutModifiers(control: true), at: 10) == .wait)
        check("the letter seen before the shortcut callback waits", policy.decide(
            curtainIsOff: true, keyDown: true, mouse: false, modifiers: shortcut, at: 10.25) == .wait)
        policy.shortcutPressed(at: 10.3)
        check("releasing keys is accepted after the curtain is on", policy.decide(
            curtainIsOff: false, keyDown: false, mouse: false,
            modifiers: CurtainShortcutModifiers(command: true), at: 10.5) == .accept)
        check("the last release ends the exemption", policy.decide(
            curtainIsOff: false, keyDown: false, mouse: false,
            modifiers: CurtainShortcutModifiers(), at: 10.75) == .accept)
        check("the next modifier pauses", policy.decide(
            curtainIsOff: false, keyDown: false, mouse: false,
            modifiers: CurtainShortcutModifiers(control: true), at: 11) == .pause)
    }

    // macOS reports input times in half-second steps but the held modifiers at once.
    private static func lateReportsOfTheShortcutContinueAgents() {
        let none = CurtainShortcutModifiers()
        func decide(_ policy: inout CurtainShortcutActivityPolicy, key: Bool = false, age: TimeInterval = 0,
                    _ modifiers: CurtainShortcutModifiers, at uptime: TimeInterval) -> CurtainShortcutActivityPolicy.Decision {
            policy.decide(curtainIsOff: false, keyDown: key, keyDownAge: age, mouse: false, modifiers: modifiers, at: uptime)
        }
        var late = CurtainShortcutActivityPolicy()
        late.shortcutPressed(at: 10)
        late.noActivity(modifiers: none, at: 10.2)
        check("a release reported after the keys are up is accepted", decide(&late, none, at: 10.45) == .accept)
        late.noActivity(modifiers: none, at: 10.7)
        check("the last modifier's release, reported in the next step, is accepted", decide(&late, none, at: 10.95) == .accept)
        check("input after the release was reported pauses", decide(&late, none, at: 11.2) == .pause)

        var tap = CurtainShortcutActivityPolicy()
        tap.shortcutPressed(at: 20)
        check("the shortcut's own key reported after a quick tap is accepted",
              decide(&tap, key: true, age: 0.2, none, at: 20.6) == .accept)
        check("the next key pauses", decide(&tap, key: true, age: 0.1, none, at: 21) == .pause)

        var old = CurtainShortcutActivityPolicy()
        old.shortcutPressed(at: 40)
        old.noActivity(modifiers: none, at: 42.5)
        check("an old shortcut does not affect the next one", old.decide(
            curtainIsOff: true, keyDown: false, mouse: false, modifiers: CurtainShortcutModifiers(control: true), at: 50) == .wait)

        var again = CurtainShortcutActivityPolicy()
        again.shortcutPressed(at: 30)
        again.noActivity(modifiers: none, at: 30.2)
        check("pressing a modifier again pauses",
              decide(&again, CurtainShortcutModifiers(command: true), at: 30.45) == .pause)
    }

    private static func otherInputStillPausesAroundCurtainShortcut() {
        func decide(accepted: Bool = false, off: Bool = true, key: Bool = false, mouse: Bool = false,
                    _ modifiers: CurtainShortcutModifiers, at uptime: TimeInterval = 20.25) -> CurtainShortcutActivityPolicy.Decision {
            var policy = CurtainShortcutActivityPolicy()
            if accepted { policy.shortcutPressed(at: 20) }
            return policy.decide(curtainIsOff: off, keyDown: key, mouse: mouse, modifiers: modifiers, at: uptime)
        }
        check("an ordinary key pauses", decide(key: true, CurtainShortcutModifiers()) == .pause)
        check("Command with a key pauses", decide(key: true, CurtainShortcutModifiers(command: true)) == .pause)
        check("another set of modifiers with a key pauses",
              decide(key: true, CurtainShortcutModifiers(control: true, option: true, command: true)) == .pause)
        check("Shift pauses", decide(CurtainShortcutModifiers(shift: true)) == .pause)
        check("a tapped modifier pauses", decide(CurtainShortcutModifiers()) == .pause)
        check("the mouse pauses while modifiers are held", decide(mouse: true, shortcut) == .pause)
        check("uncovering the displays pauses", decide(off: false, key: true, shortcut) == .pause)
        check("typing after the shortcut pauses", decide(accepted: true, off: false, key: true,
                                                        CurtainShortcutModifiers(), at: 20.75) == .pause)
        check("the mouse right after the shortcut pauses", decide(accepted: true, off: false, mouse: true,
                                                                 CurtainShortcutModifiers()) == .pause)
        var slow = CurtainShortcutActivityPolicy()
        _ = slow.decide(curtainIsOff: true, keyDown: false, mouse: false, modifiers: shortcut, at: 30)
        check("modifiers held without the letter pause", slow.decide(
            curtainIsOff: true, keyDown: false, mouse: false, modifiers: shortcut, at: 31.1) == .pause)
        var held = CurtainShortcutActivityPolicy()
        held.shortcutPressed(at: 40)
        check("keys held long after the shortcut pause", held.decide(
            curtainIsOff: false, keyDown: false, mouse: false, modifiers: shortcut, at: 42.1) == .pause)
    }

    private static func baselineComparisonFailsClosed() {
        var detector = LocalHIDActivityDetector()
        check("no baseline counts as activity", detector.isNewerThanBaseline(age: 5, at: 1))
        check("baseline is accepted", detector.start(sample: LocalHIDActivitySample(keyboardAge: 1, mouseAge: 1), at: 50))
        check("an older event is not activity", !detector.isNewerThanBaseline(age: 1.5, at: 50.5))
        check("a newer event is activity", detector.isNewerThanBaseline(age: 0.1, at: 50.5))
        check("no event ever is not activity", !detector.isNewerThanBaseline(age: .infinity, at: 50.5))
        check("an unreadable age counts as activity", detector.isNewerThanBaseline(age: .nan, at: 50.5))
    }

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
}
