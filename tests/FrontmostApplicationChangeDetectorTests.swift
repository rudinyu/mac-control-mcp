import Foundation

@main
struct FrontmostApplicationChangeDetectorTests {
    private static var failures: [String] = []

    static func main() {
        unchangedIdentityStaysQuiet()
        bundleIdentifierChangeIsDetected()
        processRestartIsDetected()
        processStartTimeChangeIsDetected()
        unavailableIdentityFailsClosed()
        invalidIdentitiesAreRejected()
        explicitReturnCanEstablishANewBaseline()

        if failures.isEmpty {
            print("FrontmostApplicationChangeDetectorTests: all checks passed")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
    }

    private static func unchangedIdentityStaysQuiet() {
        let app = identity("com.example.editor", pid: 42, start: 100)
        var detector = FrontmostApplicationChangeDetector()
        check("a valid startup identity establishes the baseline", detector.start(identity: app))
        check("the same process remains unchanged", detector.observe(identity: app) == .unchanged)
    }

    private static func bundleIdentifierChangeIsDetected() {
        var detector = FrontmostApplicationChangeDetector()
        _ = detector.start(identity: identity("com.example.editor", pid: 42, start: 100))
        check(
            "a different bundle identifier is detected",
            detector.observe(identity: identity("com.example.browser", pid: 77, start: 200)) == .changed
        )
        check(
            "the changed process becomes the next baseline",
            detector.observe(identity: identity("com.example.browser", pid: 77, start: 200)) == .unchanged
        )
    }

    private static func processRestartIsDetected() {
        var detector = FrontmostApplicationChangeDetector()
        _ = detector.start(identity: identity("com.example.editor", pid: 42, start: nil))
        check(
            "a new PID for the same bundle is detected",
            detector.observe(identity: identity("com.example.editor", pid: 43, start: nil)) == .changed
        )
    }

    private static func processStartTimeChangeIsDetected() {
        var detector = FrontmostApplicationChangeDetector()
        _ = detector.start(identity: identity("com.example.editor", pid: 42, start: 100))
        check(
            "a changed process start time is detected even with a reused PID",
            detector.observe(identity: identity("com.example.editor", pid: 42, start: 300)) == .changed
        )
    }

    private static func unavailableIdentityFailsClosed() {
        var detector = FrontmostApplicationChangeDetector()
        _ = detector.start(identity: identity("com.example.editor", pid: 42, start: 100))
        check("missing current identity is unavailable", detector.observe(identity: nil) == .unavailable)
        check(
            "polling stays unavailable until a fresh baseline is established",
            detector.observe(identity: identity("com.example.editor", pid: 42, start: 100)) == .unavailable
        )
    }

    private static func invalidIdentitiesAreRejected() {
        check("an empty bundle identifier is invalid", FrontmostApplicationIdentity(bundleIdentifier: "", processIdentifier: 42) == nil)
        check("a missing bundle identifier is invalid", FrontmostApplicationIdentity(bundleIdentifier: nil, processIdentifier: 42) == nil)
        check("a nonpositive PID is invalid", FrontmostApplicationIdentity(bundleIdentifier: "com.example.editor", processIdentifier: 0) == nil)
        check(
            "a non-finite process start time is invalid",
            FrontmostApplicationIdentity(bundleIdentifier: "com.example.editor", processIdentifier: 42, processStartTime: .infinity) == nil
        )
    }

    private static func explicitReturnCanEstablishANewBaseline() {
        var detector = FrontmostApplicationChangeDetector()
        _ = detector.start(identity: identity("com.example.agent", pid: 50, start: 400))
        check(
            "the process changed while control was with the user",
            detector.observe(identity: identity("com.example.editor", pid: 42, start: 100)) == .changed
        )
        check(
            "Return Control can baseline the current foreground process",
            detector.start(identity: identity("com.example.browser", pid: 77, start: 200))
        )
        check(
            "a fresh return baseline does not trigger an immediate pause",
            detector.observe(identity: identity("com.example.browser", pid: 77, start: 200)) == .unchanged
        )
    }

    private static func identity(_ bundleID: String, pid: Int32, start: TimeInterval?) -> FrontmostApplicationIdentity? {
        FrontmostApplicationIdentity(
            bundleIdentifier: bundleID,
            processIdentifier: pid,
            processStartTime: start
        )
    }

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
}
