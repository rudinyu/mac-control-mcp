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
        activationNotificationsAreDeliveredAndRemoved()
        activationChangesRequestImmediatePause()
        activationObserverRemainsAvailableUntilPauseAcknowledgement()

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

    private static func activationNotificationsAreDeliveredAndRemoved() {
        let notificationCenter = NotificationCenter()
        let notificationName = Notification.Name("FrontmostApplicationActivationMonitorTests.didActivate")
        let initial = identity("com.example.editor", pid: 42, start: 100)
        let activated = identity("com.example.browser", pid: 77, start: 200)
        var changes: [FrontmostApplicationChange] = []
        let monitor = FrontmostApplicationActivationMonitor(
            notificationCenter: notificationCenter,
            notificationName: notificationName,
            deliveryQueue: nil,
            identityReader: { notification in
                notification.userInfo?["identity"] as? FrontmostApplicationIdentity
            }
        )

        check(
            "an activation monitor starts from a valid baseline",
            monitor.start(baselineIdentity: initial) { changes.append($0) }
        )
        check("the activation observer is installed", monitor.isMonitoring)
        check(
            "refreshing an active monitor does not install another observer",
            monitor.start(baselineIdentity: initial) { changes.append($0) }
        )
        notificationCenter.post(name: notificationName, object: nil, userInfo: ["identity": activated as Any])
        check(
            "an activation notification is delivered once and changes the baseline",
            changes == [.changed]
        )

        monitor.stop()
        check("stopping removes the activation observer", !monitor.isMonitoring)
        notificationCenter.post(name: notificationName, object: nil, userInfo: ["identity": initial as Any])
        check("stopped observers receive no later activation event", changes == [.changed])

        check(
            "a stopped monitor can install one fresh observer",
            monitor.start(baselineIdentity: initial) { changes.append($0) }
        )
        notificationCenter.post(name: notificationName, object: nil, userInfo: ["identity": activated as Any])
        check("a resumed monitor receives the next activation exactly once", changes == [.changed, .changed])
        notificationCenter.post(name: notificationName, object: nil, userInfo: ["identity": "malformed"])
        check("a missing or malformed activation identity fails closed", changes.last == .unavailable)
        check("an unavailable activation identity requires a pause", changes.last?.requiresPause == true)
        notificationCenter.post(name: notificationName, object: nil, userInfo: [:])
        check("an activation notification with no identity key fails closed", changes.last == .unavailable)
        monitor.stop()
    }

    private static func activationChangesRequestImmediatePause() {
        let notificationCenter = NotificationCenter()
        let notificationName = Notification.Name("FrontmostApplicationActivationMonitorTests.immediatePause")
        let initial = identity("com.example.editor", pid: 42, start: 100)
        let activated = identity("com.example.browser", pid: 77, start: 200)
        var pauseRequested = false
        let monitor = FrontmostApplicationActivationMonitor(
            notificationCenter: notificationCenter,
            notificationName: notificationName,
            deliveryQueue: nil,
            identityReader: { notification in
                notification.userInfo?["identity"] as? FrontmostApplicationIdentity
            }
        )

        _ = monitor.start(baselineIdentity: initial) { change in
            pauseRequested = change.requiresPause
        }
        notificationCenter.post(name: notificationName, object: nil, userInfo: ["identity": activated as Any])
        check(
            "an activation identity change requests the coordinator pause during notification delivery",
            pauseRequested
        )
        monitor.stop()
    }

    private static func activationObserverRemainsAvailableUntilPauseAcknowledgement() {
        let notificationCenter = NotificationCenter()
        let notificationName = Notification.Name("FrontmostApplicationActivationMonitorTests.pauseLifecycle")
        let initial = identity("com.example.editor", pid: 42, start: 100)
        let firstActivation = identity("com.example.browser", pid: 77, start: 200)
        let secondActivation = identity("com.example.notes", pid: 88, start: 300)
        var changes: [FrontmostApplicationChange] = []
        let monitor = FrontmostApplicationActivationMonitor(
            notificationCenter: notificationCenter,
            notificationName: notificationName,
            deliveryQueue: nil,
            identityReader: { notification in
                notification.userInfo?["identity"] as? FrontmostApplicationIdentity
            }
        )
        _ = monitor.start(baselineIdentity: initial) { changes.append($0) }

        notificationCenter.post(name: notificationName, object: nil, userInfo: ["identity": firstActivation as Any])
        check("a pause request leaves its observer installed while acknowledgement is pending", monitor.isMonitoring)
        notificationCenter.post(name: notificationName, object: nil, userInfo: ["identity": secondActivation as Any])
        check("events remain observable after an unacknowledged pause attempt", changes == [.changed, .changed])

        // The coordinator removes the observer only after the pause is acknowledged.
        monitor.stop()
        check("a confirmed pause releases the activation observer", !monitor.isMonitoring)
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
