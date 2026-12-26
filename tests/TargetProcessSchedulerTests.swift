import Darwin
import Foundation

private var failures = 0

private func check(_ name: String, _ passed: Bool) {
    print(passed ? "ok   \(name)" : "FAIL \(name)")
    if !passed { failures += 1 }
}

private final class SchedulerChild {
    let process: Process
    let input: Pipe
    let output: Pipe
    private var bufferedOutput = Data()

    init(process: Process, input: Pipe, output: Pipe) {
        self.process = process
        self.input = input
        self.output = output
    }

    func readLine(timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while true {
            if let newline = bufferedOutput.firstIndex(of: 0x0a) {
                let line = bufferedOutput[..<newline]
                bufferedOutput.removeSubrange(...newline)
                return String(data: line, encoding: .utf8)
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor,
                                    events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(min(Double(Int32.max), max(1, ceil(remaining * 1_000))))
            let ready = poll(&descriptor, 1, milliseconds)
            guard ready > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: 1_024)
            let count = Darwin.read(descriptor.fd, &bytes, bytes.count)
            guard count > 0 else { return nil }
            bufferedOutput.append(contentsOf: bytes.prefix(count))
        }
    }

    func releaseAndWait() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.waitUntilExit() }
    }

    func terminateAndWait() {
        if process.isRunning { process.terminate() }
        if process.isRunning { process.waitUntilExit() }
        try? input.fileHandleForWriting.close()
    }

    deinit { terminateAndWait() }
}

@main
private enum TargetProcessSchedulerTests {
    static func main() {
        if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--scheduler-child" {
            exit(runChild(Array(CommandLine.arguments.dropFirst(2))))
        }
        if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--generation-child" {
            exit(runGenerationChild(Array(CommandLine.arguments.dropFirst(2))))
        }

        testIdentityAndRoutePolicy()
        testUserHandoffLockTimeoutClassification()
        testUserHandoffLockTimeoutWiring()
        testRegionWaitHoldsOnlyItsApp()
        testMenuBarExtraTargetScheduling()
        testDockApplicationItemTargetScheduling()
        testMenuBarExtraAccessoryIdentityRevalidationWiring()
        testScreenshotMarkupLockPlanWiring()
        testWindowReferenceGenerationGuardWiring()
        testDifferentProcessesOverlap()
        testSameProcessAcrossWindowsSerializes()
        testLegacyExclusiveCompatibility()
        testGlobalExclusiveWaitsForEveryTarget()
        testTimeoutAndCancellationReleaseSharedLease()
        testChildExitReleasesTargetLease()
        testCrossProcessGenerationInvalidation()
        testGenerationCancellationAndCorruptionFailClosed()

        if failures > 0 {
            print("\(failures) target scheduler test(s) failed")
            exit(1)
        }
        print("All target process scheduler tests passed")
    }

    private static func testIdentityAndRoutePolicy() {
        let identity = makeIdentity(pid: 401, seconds: 1_700_000_000, microseconds: 123)
        check("same bundle, PID, and process start match", identity.matches(
            bundleIdentifier: identity.bundleIdentifier, pid: identity.pid,
            processStartSeconds: identity.processStartSeconds,
            processStartMicroseconds: identity.processStartMicroseconds))
        check("reused PID with a different process start fails closed", !identity.matches(
            bundleIdentifier: identity.bundleIdentifier, pid: identity.pid,
            processStartSeconds: identity.processStartSeconds + 1,
            processStartMicroseconds: identity.processStartMicroseconds))
        let observed = TargetProcessIdentity(observedBundleIdentifier: nil, pid: 402,
                                             processStartSeconds: 1_700_000_000, processStartMicroseconds: 5)
        let relaunched = TargetProcessIdentity(observedBundleIdentifier: nil, pid: 402,
                                               processStartSeconds: 1_700_000_001, processStartMicroseconds: 5)
        check("an app without a bundle ID can be observed", observed?.isObservationOnly == true && observed != relaunched)
        check("an ordinary identity is not observation-only", !identity.isObservationOnly)
        check("mac_wait accepts only the process identity pinned at request start",
              TargetProcessObservationPolicy.matchesPinnedProcess(identity, current: identity))
        check("mac_wait rejects a reused PID after its initial process was pinned",
              !TargetProcessObservationPolicy.matchesPinnedProcess(
                identity, current: makeIdentity(pid: identity.pid,
                                                seconds: identity.processStartSeconds + 1,
                                                microseconds: identity.processStartMicroseconds)))
        check("bundle mismatch fails closed", !identity.matches(
            bundleIdentifier: "org.example.other", pid: identity.pid,
            processStartSeconds: identity.processStartSeconds,
            processStartMicroseconds: identity.processStartMicroseconds))
        check("same process identity has one lock key across windows", identity.lockName == makeIdentity(
            pid: identity.pid, seconds: identity.processStartSeconds,
            microseconds: identity.processStartMicroseconds).lockName)
        check("mac_mouse validates its implicit last-capture baseline",
              TargetProcessObservationPolicy.shouldValidateLastCapture(
                tool: "mac_mouse", requestScreenshotID: nil, captureScreenshotID: "capture-1"))
        check("matching explicit screenshot IDs validate the last capture",
              TargetProcessObservationPolicy.shouldValidateLastCapture(
                tool: "mac_ax_action", requestScreenshotID: "capture-1", captureScreenshotID: "capture-1"))
        check("AX-only handlers do not consume the last screenshot baseline",
              !TargetProcessObservationPolicy.shouldValidateLastCapture(
                tool: "mac_ax_action", requestScreenshotID: nil, captureScreenshotID: "capture-1"))
        let firstCopy = TargetProcessAppDescriptor(identity: identity, localizedName: "Fixture")
        let secondCopy = TargetProcessAppDescriptor(
            identity: makeIdentity(pid: 402, seconds: 1_700_000_010, microseconds: 10),
            localizedName: "Fixture")
        check("ambiguous app names fail closed", TargetProcessIdentityResolver.unique(
            query: "Fixture", from: [firstCopy, secondCopy]) == nil)
        check("an explicit PID resolves one matching app copy", TargetProcessIdentityResolver.unique(
            query: "Fixture", pid: 402, from: [firstCopy, secondCopy]) == secondCopy.identity)
        check("ambiguous bundle copies fail closed", TargetProcessIdentityResolver.unique(
            query: identity.bundleIdentifier, from: [firstCopy,
                TargetProcessAppDescriptor(identity: secondCopy.identity, localizedName: "Another Name")]) == nil)

        check("named AX tree read maps to an app target", route("mac_ui_tree", ["app": "org.example.reader"])
              == .appQuery("org.example.reader", pid: nil))
        check("rooted AX find maps to its exact ref", route("mac_find", ["root": "a1b2c3.4"])
              == .accessibilityRef("a1b2c3.4"))
        check("dialog inspection maps to its owner-window ref", route("mac_dialog_inspect", [
            "app": "org.example.reader", "owner_window_ref": "a1b2c3.5"
        ]) == .accessibilityRef("a1b2c3.5"))
        check("read-only menu resolution maps to an app target", route("mac_menu_resolve", [
            "app": "org.example.reader", "path": ["File", "Export"]
        ]) == .appQuery("org.example.reader", pid: nil))
        check("unrooted find maps to a unique app target", route("mac_find", [
            "app": "org.example.reader", "query": "Save"
        ]) == .appQuery("org.example.reader", pid: nil))
        check("background screenshot maps to its named app", route("mac_screenshot", [
            "app": "org.example.reader", "background": true
        ]) == .appQuery("org.example.reader", pid: nil))
        check("background screenshot markup maps to its named app", route("mac_screenshot_markup", [
            "app": "org.example.reader", "background": true
        ]) == .appQuery("org.example.reader", pid: nil))
        check("background computer-use screenshot accepts an exact PID", route("mac_computer_use", [
            "app": "org.example.reader", "action": "screenshot", "pid": 412
        ]) == .appQuery("org.example.reader", pid: 412))
        check("background AX action maps by ref", route("mac_ax_action", [
            "app": "org.example.reader", "ref": "a1b2c3.6", "action": "press", "background": true
        ]) == .accessibilityRef("a1b2c3.6"))
        check("AX text selection maps by ref", route("mac_ax_select_text", [
            "app": "org.example.reader", "ref": "a1b2c3.7"
        ]) == .accessibilityRef("a1b2c3.7"))
        check("background AX mutation is target scoped", TargetProcessRoutePolicy.mutationScope(
            tool: "mac_ax_action", arguments: ["app": "org.example.reader", "ref": "a1b2c3.8",
                                                "action": "press", "background": true],
            mutatingMenuOperation: false) == .target)
        check("foreground and unknown AX actions fail closed globally", TargetProcessRoutePolicy.mutationScope(
            tool: "mac_ax_action", arguments: ["app": "org.example.reader", "ref": "a1b2c3.8",
                                                "action": "future_action", "background": false],
            mutatingMenuOperation: false) == .global)
        check("menu mutations use the global generation", TargetProcessRoutePolicy.mutationScope(
            tool: "mac_menu_resolve", arguments: ["app": "org.example.reader"],
            mutatingMenuOperation: true) == .global)
        check("screen curtain changes use the global generation", TargetProcessRoutePolicy.mutationScope(
            tool: "mac_curtain_enable", arguments: [:], mutatingMenuOperation: false) == .global)
        check("background screenshots only observe the target generation", TargetProcessRoutePolicy.mutationScope(
            tool: "mac_screenshot", arguments: ["app": "org.example.reader", "background": true],
            mutatingMenuOperation: false) == .none)
        check("visible-desktop screenshots invalidate the global epoch", TargetProcessRoutePolicy.mutationScope(
            tool: "mac_screenshot", arguments: ["background": false],
            mutatingMenuOperation: false) == .global)
        let globalMutationRoutes: [(String, [String: Any])] = [
            ("mac_mouse", ["action": "click"]),
            ("mac_browser_action", ["action": "click"]),
            ("mac_launch_app", ["bundle_id": "org.example.reader"]),
            ("mac_record_start", ["duration_seconds": 10]),
            ("mac_window", ["action": "move"]),
            ("mac_agent_display", ["action": "restore"]),
            ("mac_computer_use", ["action": "click", "background": true]),
            ("mac_computer_use", ["app": "org.example.reader", "action": "click", "background": false]),
            ("mac_computer_use", ["app": "org.example.reader", "action": "key", "background": 1]),
            ("mac_computer_use", ["app": "org.example.reader", "action": "screenshot", "background": false]),
            ("mac_type_text", ["app": "org.example.reader", "text": "a"]),
            ("mac_type_text", ["app": "org.example.reader", "text": "a", "background": false]),
            ("mac_type_text", ["text": "a", "background": true]),
            ("mac_key", ["app": " ", "key": "a", "background": true]),
            ("mac_scroll", ["app": "org.example.reader", "vertical": 1, "background": true]),
            ("mac_paste_clipboard", ["app": "org.example.reader", "background": true])
        ]
        for (tool, arguments) in globalMutationRoutes {
            check("\(tool) mutation advances global epoch",
                  TargetProcessRoutePolicy.mutationScope(tool: tool, arguments: arguments,
                                                        mutatingMenuOperation: false) == .global)
        }
        let backgroundInputRoutes: [(String, [String: Any])] = [
            ("mac_computer_use", ["app": "org.example.reader", "action": "click"]),
            ("mac_computer_use", ["app": "org.example.reader", "action": "key", "background": true]),
            ("mac_type_text", ["app": "org.example.reader", "text": "a", "background": true]),
            ("mac_key", ["app": "org.example.reader", "key": "a", "background": true]),
            ("mac_mouse", ["app": "org.example.reader", "action": "click", "background": true])
        ]
        for (tool, arguments) in backgroundInputRoutes {
            check("background \(tool) input ends only its app's observations but still takes turns",
                  TargetProcessRoutePolicy.mutationScope(tool: tool, arguments: arguments,
                                                        mutatingMenuOperation: false) == .target
                  && TargetProcessOperationLockPlan.make(tool: tool, arguments: arguments,
                                                         isInputTool: true, hasObservationScope: false,
                                                         mutatingMenuOperation: false) == .globalExclusive)
        }
        check("curtain enable holds no call-wide lease, which MacControl.app needs to cover the displays",
              TargetProcessOperationLockPlan.make(tool: "mac_curtain_enable", arguments: [:],
                                                  isInputTool: true, hasObservationScope: false,
                                                  mutatingMenuOperation: false) == .unlocked)
        check("mac_wait uses per-poll leases instead of a call-wide lease",
              TargetProcessOperationLockPlan.make(tool: "mac_wait", arguments: ["app": "org.example.reader"],
                                                  isInputTool: false, hasObservationScope: false,
                                                  mutatingMenuOperation: false) == .unlocked)

        check("foreground screenshot stays global", route("mac_screenshot", [
            "app": "org.example.reader", "background": false
        ]) == nil)
        check("mouse event stays global even when background-targeted", route("mac_mouse", [
            "app": "org.example.reader", "background": true, "action": "click"
        ]) == nil)
        check("clipboard paste stays global", route("mac_paste_clipboard", [
            "app": "org.example.reader", "background": true
        ]) == nil)
        check("browser bridge actions stay global", route("mac_browser_action", [
            "browser": "chrome", "action": "click"
        ]) == nil)
        check("menu mutation stays global", route("mac_menu_resolve", [
            "app": "org.example.reader", "path": ["File", "Export"], "press_target": true
        ], mutatingMenuOperation: true) == nil)
        check("malformed menu mutation flags stay global", route("mac_menu_resolve", [
            "app": "org.example.reader", "path": ["File", "Export"], "press_target": "true"
        ]) == nil)
        check("AX focus and raise stay global", route("mac_ax_action", [
            "app": "org.example.reader", "ref": "a1b2c3.8", "action": "focus", "background": true
        ]) == nil)
        check("computer-use input stays global", route("mac_computer_use", [
            "app": "org.example.reader", "action": "click", "background": true
        ]) == nil)
        check("launch stays global", route("mac_launch_app", ["bundle_id": "org.example.reader"]) == nil)
        check("recording stays global", route("mac_record_start", ["duration_seconds": 10]) == nil)
        check("recording stop stays global", route("mac_record_stop", ["recording_id": "synthetic"]) == nil)
        check("window movement stays global", route("mac_window", ["action": "move", "ref": "a1b2c3.9"]) == nil)
        check("agent display movement stays global", route("mac_agent_display", ["action": "move"]) == nil)
        check("curtain operations stay global", route("mac_curtain_enable", [:]) == nil)
        check("unknown operations stay global", route("mac_future_action", ["app": "org.example.reader"]) == nil)
    }

    private static func testUserHandoffLockTimeoutClassification() {
        check("readable paused handoff state timeout becomes setup disposition",
              UserHandoffLockTimeoutPolicy.disposition(
                handoffStateIsPaused: true) == .pausedUserControlSetup)
        check("readable resumed handoff state timeout stays generic busy",
              UserHandoffLockTimeoutPolicy.disposition(
                handoffStateIsPaused: false) == .genericBusy)
        check("missing handoff state timeout stays generic busy",
              UserHandoffLockTimeoutPolicy.disposition(
                handoffStateIsPaused: nil) == .genericBusy)
        check("unreadable handoff state timeout stays generic busy",
              UserHandoffLockTimeoutPolicy.disposition(
                handoffStateIsPaused: nil) == .genericBusy)
    }

    private static func testUserHandoffLockTimeoutWiring() {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MacControl/MacControl.swift")
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
            check("load handoff timeout wiring source", false)
            return
        }
        let timeoutPolicyCallCount = source.components(separatedBy: "throw lockTimeoutFailure(").count - 1
        check("every required lock timeout path uses the handoff-aware failure helper",
              timeoutPolicyCallCount == 7)
        check("every shared input wait stops as soon as the user has control",
              source.components(separatedBy: "stopWaiting: userHandoffIsPaused").count - 1 == 4
                && source.contains("guard !userHandoffIsPaused() else {"))
        check("a stop also ends pointer and keyboard input that is already running",
              source.contains("if UserHandoffInputGate.endsRunningInput(tool: name) {\n                    cancellation.stopCheck = {")
                && source.components(separatedBy: "cancellation.stopCheck = ").count - 1 == 1)
        check("a wait that never read the app does not report that nothing matched",
              source.contains("if userHandoffIsPaused(), try inputLockIsTaken() { throw lockTimeoutFailure(busyMessage: busyMessage) }")
                && source.contains("guard checked else { throw lockTimeoutFailure(busyMessage: busyMessage) }"))
        check("curtain enable timeout uses the handoff-aware failure policy",
              source.contains("busyMessage: \"Another mac-control server is still using the shared input channel; the Screen Curtain was not requested. Try again.\")"))
        check("target process timeout uses the handoff-aware failure policy",
              source.contains("targetProcessScheduler.acquire(")
                && source.contains("busyMessage: \"Another mac-control server is using this app or the shared input channel. Try again.\")"))
        check("global input timeout uses the handoff-aware failure policy",
              source.contains("inputLock.lock(timeout: inputLockSeconds, cancellation: cancellation,")
                && source.contains("busyMessage: \"The shared input lock remained held by another mac-control server after this call waited"))
        check("timeout policy re-reads handoff state for every locked operation",
              source.contains("let handoffState: UserHandoffState? = try? UserHandoffStateStore.read()")
                && !source.contains("let handoffState: UserHandoffState? = isHandoffMutation"))
        check("paused timeout shares the normal user-control setup message",
              source.contains("ToolFailure(Self.userHandoffPausedMessage, .setup)"))
    }

    private static func testScreenshotMarkupLockPlanWiring() {
        let background = TargetProcessOperationLockPlan.make(
            tool: "mac_screenshot_markup",
            arguments: ["app": "org.example.reader", "background": true],
            isInputTool: false, hasObservationScope: false,
            mutatingMenuOperation: false)
        check("background screenshot markup enters callTool target-lock path",
              background == .processTarget(.appQuery("org.example.reader", pid: nil))
              && background.requiresLock)

        let foreground = TargetProcessOperationLockPlan.make(
            tool: "mac_screenshot_markup",
            arguments: ["app": "org.example.reader", "background": false],
            isInputTool: false, hasObservationScope: false,
            mutatingMenuOperation: false)
        check("non-background screenshot markup falls back to global exclusive lock",
              foreground == .globalExclusive && foreground.requiresLock
              && foreground.targetRoute == nil)
    }

    private static func testRegionWaitHoldsOnlyItsApp() {
        func plan(_ arguments: [String: Any]) -> TargetProcessOperationLockPlan {
            TargetProcessOperationLockPlan.make(tool: "mac_computer_use", arguments: arguments, isInputTool: true,
                                                hasObservationScope: true, mutatingMenuOperation: false)
        }
        let app = "org.example.reader"
        check("a background region wait holds only its app",
              plan(["app": app, "action": "wait_region"]) == .processTarget(.appQuery(app, pid: nil))
              && plan(["app": app, "action": "wait_region", "background": true, "pid": 42])
                == .processTarget(.appQuery(app, pid: 42)))
        check("a foreground region wait and background input stay globally exclusive",
              plan(["app": app, "action": "wait_region", "background": false]) == .globalExclusive
              && plan(["app": app, "action": "click"]) == .globalExclusive
              && plan(["app": app, "action": "type"]) == .globalExclusive)
        check("a region wait changes no generation",
              TargetProcessRoutePolicy.mutationScope(tool: "mac_computer_use",
                                                     arguments: ["app": app, "action": "wait_region"],
                                                     mutatingMenuOperation: false) == .none)
        let source = (try? String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MacControl/MacControl.swift"),
                                  encoding: .utf8)) ?? ""
        check("a region wait's lease and capture gate belong to its app and use its deadline",
              source.contains("lease = try computerUseWaitRegionLease(targetIdentity, arguments: args,")
              && source.contains("\"region-capture-\\($0.lockName)\"")
              && source.contains("TimeInterval(deadline.remainingNanoseconds() ?? 0) / 1_000_000_000"))

        func body(from start: String, to end: String) -> String {
            guard let lower = source.range(of: start),
                  let upper = source.range(of: end, range: lower.upperBound..<source.endIndex) else { return "" }
            return String(source[lower.lowerBound..<upper.lowerBound])
        }
        let recheck = "try requireContinuedObservation(of:"
        let regionCheck = body(from: "private func computerUseWaitRegionValidate(", to: "private func computerUseWaitRegionSurfacesMatch(")
        let regionWait = body(from: "private func computerUseWaitRegion(", to: "private func computerUseWaitRegionValidate(")
        let sample = regionWait.components(separatedBy: "ComputerUseScreen.capture(")
        check("a region wait checks the grant before and after every capture",
              regionCheck.contains(recheck) && sample.count == 2
              && sample.allSatisfy { $0.contains("self.computerUseWaitRegionValidate(") })
        let afterInput = body(from: "if waitAfterMilliseconds > 0 {", to: "private func computerUseForegroundMatches(")
        let followUp = afterInput.components(separatedBy: "ComputerUseScreen.capture(")
        let recheckedWait = body(from: "ComputerUsePostActionWait.wait(waitAfterMilliseconds,", to: "} catch")
        check("an input action checks the grant while it waits, before its follow-up capture and before returning it",
              recheckedWait.contains("recheck: {") && recheckedWait.contains(recheck) && followUp.count == 2
              && followUp[0].components(separatedBy: recheck).count == 3
              && (followUp[1].components(separatedBy: "return try computerUseResponse(").first?.contains(recheck) ?? false))
        let poll = body(from: "private func waitPollObservation(", to: "private func wait(_ args").components(separatedBy: "= search(scope")
        check("mac_wait checks the grant before and after every search",
              poll.count == 2 && poll.allSatisfy { $0.contains(recheck) })
    }

    private static func testMenuBarExtraTargetScheduling() {
        let query = "org.example.status.utility"
        let candidate = route("mac_menu_bar_extras", ["app": query])
        let lockPlan = TargetProcessOperationLockPlan.make(
            tool: "mac_menu_bar_extras", arguments: ["app": query],
            isInputTool: false, hasObservationScope: true,
            mutatingMenuOperation: false)
        check("app-owned menu extra read maps to its explicit app process target",
              candidate == .menuBarExtraAppQuery(query, pid: nil)
                && lockPlan == .processTarget(.menuBarExtraAppQuery(query, pid: nil)))

        let missingCandidate = route("mac_menu_bar_extras", [:])
        let blankCandidate = route("mac_menu_bar_extras", ["app": " \n "])
        let missingLockPlan = TargetProcessOperationLockPlan.make(
            tool: "mac_menu_bar_extras", arguments: [:],
            isInputTool: false, hasObservationScope: true,
            mutatingMenuOperation: false)
        check("missing or blank app target fails closed to the global lease",
              missingCandidate == nil && blankCandidate == nil
                && missingLockPlan == .globalExclusive)

        let first = makeIdentity(pid: 991, seconds: 1_700_000_099, microseconds: 99,
                                 bundle: "org.example.status.first")
        let second = makeIdentity(pid: 992, seconds: 1_700_000_100, microseconds: 100,
                                  bundle: "org.example.status.second")
        let ambiguousApps = [
            TargetProcessAppDescriptor(identity: first, localizedName: "Shared Status Name"),
            TargetProcessAppDescriptor(identity: second, localizedName: "Shared Status Name")
        ]
        let ambiguousCandidate = route("mac_menu_bar_extras", ["app": "Shared Status Name"])
        let ambiguousResolution: TargetProcessIdentity? = {
            guard case .menuBarExtraAppQuery(let query, let pid) = ambiguousCandidate else { return nil }
            return TargetProcessIdentityResolver.unique(query: query, pid: pid, from: ambiguousApps)
        }()
        check("ambiguous app name has no process identity to schedule",
              ambiguousCandidate == .menuBarExtraAppQuery("Shared Status Name", pid: nil)
                && ambiguousResolution == nil)
    }

    private static func testDockApplicationItemTargetScheduling() {
        let query = "org.example.dock-target"
        let candidate = route("mac_dock_app_item", ["app": query])
        let lockPlan = TargetProcessOperationLockPlan.make(
            tool: "mac_dock_app_item", arguments: ["app": query],
            isInputTool: false, hasObservationScope: true,
            mutatingMenuOperation: false)
        check("Dock app-item reads use a target-scoped regular-app lease",
              candidate == .appQuery(query, pid: nil)
                && lockPlan == .processTarget(.appQuery(query, pid: nil))
                && TargetProcessRoutePolicy.mutationScope(
                    tool: "mac_dock_app_item", arguments: ["app": query],
                    mutatingMenuOperation: false) == .none)

        let missing = TargetProcessOperationLockPlan.make(
            tool: "mac_dock_app_item", arguments: [:],
            isInputTool: false, hasObservationScope: true,
            mutatingMenuOperation: false)
        let blank = route("mac_dock_app_item", ["app": " \n "])
        let first = makeIdentity(pid: 981, seconds: 1_700_000_091, microseconds: 91,
                                 bundle: query)
        let second = makeIdentity(pid: 982, seconds: 1_700_000_092, microseconds: 92,
                                  bundle: "org.example.dock-other")
        let descriptors = [TargetProcessAppDescriptor(identity: first, localizedName: "Dock Target"),
                           TargetProcessAppDescriptor(identity: second, localizedName: "Dock Target")]
        check("missing and ambiguous Dock targets never resolve to one app lease",
              missing == .globalExclusive && blank == nil
                && TargetProcessIdentityResolver.unique(query: "Dock Target", from: descriptors) == nil)
    }

    private static func testMenuBarExtraAccessoryIdentityRevalidationWiring() {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MacControl/MacControl.swift")
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8),
              let resolverStart = source.range(of: "private func resolveScheduledTargetIdentity("),
              let resolverEnd = source.range(of: "private func processIdentityForScheduling(",
                                             range: resolverStart.lowerBound..<source.endIndex),
              let applicationStart = source.range(of: "private func currentMenuBarExtraScheduledApplication("),
              let waitingStart = source.range(of: "private func scheduledTargetStillMatches(",
                                              range: applicationStart.lowerBound..<source.endIndex),
              let waitingEnd = source.range(of: "private func pinnedScheduledApplication(",
                                            range: waitingStart.lowerBound..<source.endIndex),
              let menuExtrasStart = source.range(of: "private func menuBarExtras(_ args: [String: Any])"),
              let menuExtrasEnd = source.range(of: "private func menuBarExtrasResult(",
                                               range: menuExtrasStart.lowerBound..<source.endIndex),
              let targetResolverStart = source.range(of: "private func menuBarExtrasTargetApplication("),
              let targetResolverEnd = source.range(of: "private func menuBarExtraProcessIdentity(",
                                                   range: targetResolverStart.lowerBound..<source.endIndex) else {
            check("load menu extra scheduler identity wiring", false)
            return
        }
        let resolver = source[resolverStart.lowerBound..<resolverEnd.lowerBound]
        let application = source[applicationStart.lowerBound..<waitingStart.lowerBound]
        let waiting = source[waitingStart.lowerBound..<waitingEnd.lowerBound]
        let menuExtras = source[menuExtrasStart.lowerBound..<menuExtrasEnd.lowerBound]
        let targetResolver = source[targetResolverStart.lowerBound..<targetResolverEnd.lowerBound]
        let revalidateBeforeAXRead: Bool = {
            guard let revalidation = menuExtras.range(of: "let readTarget = try menuBarExtrasTargetApplication"),
                  let axRead = menuExtras.range(of: "let snapshot = MenuBarExtraAXReader().snapshot(for: owner)") else {
                return false
            }
            return revalidation.lowerBound < axRead.lowerBound
        }()
        check("menu extra scheduler resolves regular and accessory GUI apps",
              resolver.contains("case .menuBarExtraAppQuery") && resolver.contains("guiApps()")
                && application.contains("activationPolicy == .accessory"))
        check("menu extra process identity is revalidated after waiting",
              waiting.contains("case .menuBarExtraAppQuery")
                && waiting.contains("currentMenuBarExtraScheduledApplication(identity, query: query)")
                && waiting.contains("resolveScheduledTargetIdentity(candidate) == identity"))
        check("menu extra handler keeps and revalidates the scheduler-pinned process before AX read",
              menuExtras.contains("pinnedTargetIdentity = activeTargetProcessIdentity")
                && menuExtras.contains("menuBarExtrasTargetApplication(query, pinnedIdentity: pinnedTargetIdentity)")
                && menuExtras.contains("let expectedTargetIdentity = pinnedTargetIdentity ?? resolvedTargetIdentity")
                && menuExtras.contains("menuBarExtrasTargetApplication(query, pinnedIdentity: expectedTargetIdentity)")
                && menuExtras.contains("processIdentityForScheduling(readTarget) == expectedTargetIdentity")
                && revalidateBeforeAXRead)
        check("menu extra target selection uses only GUI apps and exact process identity",
              targetResolver.contains("guiApps()")
                && targetResolver.contains("MenuBarExtraTargetResolver.resolve(query: query, from: candidates)")
                && targetResolver.contains("processIdentityForScheduling(application) == exactIdentity")
                && targetResolver.contains("menuBarExtraProcessIdentity(pinnedIdentity) != identity"))
        check("menu extra query validation uses the schema's Unicode scalar length",
              source.contains("app.unicodeScalars.count <= 200")
                && menuExtras.contains("query.unicodeScalars.count <= 200"))
    }

    private static func testWindowReferenceGenerationGuardWiring() {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MacControl/MacControl.swift")
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8),
              let validatorStart = source.range(of: "private func validatePriorObservations("),
              let validatorEnd = source.range(of: "private func currentScheduledApplication(",
                                              range: validatorStart.lowerBound..<source.endIndex),
              let callSite = source.range(of: "try validatePriorObservations(args, tool: name, under: stampBeforeMutation)") else {
            check("load production stale-ref validation wiring", false)
            return
        }
        let validator = source[validatorStart.lowerBound..<validatorEnd.lowerBound]
        let callTool = source[callSite.lowerBound..<source.endIndex]
        let referenceKeyDeclaration = validator.split(separator: "\n").first {
            $0.contains("let referenceKeys =")
        } ?? ""
        let expectedReferenceKeys = ["ref", "root", "owner_window_ref", "window_ref", "window", "field"]
        let validatesEveryInputReference = expectedReferenceKeys.allSatisfy {
            referenceKeyDeclaration.contains("\"\($0)\"")
        }
        let validatesWindowAndFieldInputs = validatesEveryInputReference
            && validator.contains("for key in referenceKeys")
            && validator.contains("TargetProcessObservationPolicy.accepts")
            && validator.contains(".staleRef")
        let handlerDispatchFollowsValidation = callTool.range(
            of: "result = try { () throws -> [String: Any] in") != nil
        check("stale window and field refs are generation-checked before handler dispatch",
              validatesWindowAndFieldInputs && handlerDispatchFollowsValidation)
    }

    private static func testDifferentProcessesOverlap() {
        let scope = uniqueScope()
        let first = makeIdentity(pid: 501, seconds: 1_700_000_001, microseconds: 1,
                                 bundle: "org.example.status.one")
        let second = makeIdentity(pid: 502, seconds: 1_700_000_002, microseconds: 2,
                                  bundle: "org.example.status.two")
        let descriptors = [
            TargetProcessAppDescriptor(identity: first, localizedName: "Status One"),
            TargetProcessAppDescriptor(identity: second, localizedName: "Status Two")
        ]
        let firstPlan = TargetProcessOperationLockPlan.make(
            tool: "mac_menu_bar_extras", arguments: ["app": "Status One"],
            isInputTool: false, hasObservationScope: true,
            mutatingMenuOperation: false)
        let secondPlan = TargetProcessOperationLockPlan.make(
            tool: "mac_menu_bar_extras", arguments: ["app": "Status Two"],
            isInputTool: false, hasObservationScope: true,
            mutatingMenuOperation: false)
        check("menu extra read plans keep distinct named app targets",
              firstPlan == .processTarget(.menuBarExtraAppQuery("Status One", pid: nil))
                && secondPlan == .processTarget(.menuBarExtraAppQuery("Status Two", pid: nil)))
        let firstResolved = TargetProcessIdentityResolver.unique(query: "Status One", from: descriptors)
        let secondResolved = TargetProcessIdentityResolver.unique(query: "Status Two", from: descriptors)
        check("menu extra app targets resolve to the identities used by process scheduling",
              firstResolved == first && secondResolved == second)
        defer { removeLockFiles(scope: scope, identities: [first, second]) }
        guard let firstResolved, let secondResolved,
              let a = startChild(mode: "target", scope: scope, identity: firstResolved, windowID: 11),
              a.readLine(timeout: 3) == "ACQUIRED",
              let b = startChild(mode: "target", scope: scope, identity: secondResolved, windowID: 12) else {
            check("independent synthetic clients start", false)
            return
        }
        defer { a.releaseAndWait(); b.releaseAndWait() }
        check("different process targets overlap", b.readLine(timeout: 2) == "ACQUIRED")
    }

    private static func testSameProcessAcrossWindowsSerializes() {
        let scope = uniqueScope()
        let target = makeIdentity(pid: 601, seconds: 1_700_000_003, microseconds: 3)
        defer { removeLockFiles(scope: scope, identities: [target]) }
        guard let firstWindow = startChild(mode: "target", scope: scope, identity: target, windowID: 21),
              firstWindow.readLine(timeout: 3) == "ACQUIRED",
              let secondWindow = startChild(mode: "target", scope: scope, identity: target, windowID: 22) else {
            check("same-process synthetic clients start", false)
            return
        }
        defer { firstWindow.releaseAndWait(); secondWindow.releaseAndWait() }
        let earlyLine = secondWindow.readLine(timeout: 0.2)
        let waited = earlyLine == nil
        firstWindow.releaseAndWait()
        check("same process across different windows serializes", waited
              && secondWindow.readLine(timeout: 3) == "ACQUIRED")
    }

    private static func testLegacyExclusiveCompatibility() {
        let scope = uniqueScope()
        let target = makeIdentity(pid: 701, seconds: 1_700_000_004, microseconds: 4)
        defer { removeLockFiles(scope: scope, identities: [target]) }
        guard let legacy = startChild(mode: "legacy", scope: scope, identity: target, windowID: 31),
              legacy.readLine(timeout: 3) == "ACQUIRED",
              let targetClient = startChild(mode: "target", scope: scope, identity: target, windowID: 32) else {
            check("legacy exclusive client starts", false)
            return
        }
        defer { legacy.releaseAndWait(); targetClient.releaseAndWait() }
        let targetWaited = targetClient.readLine(timeout: 0.2) == nil
        legacy.releaseAndWait()
        let targetResumed = targetClient.readLine(timeout: 3) == "ACQUIRED"
        targetClient.releaseAndWait()

        guard let targetHolder = startChild(mode: "target", scope: scope, identity: target, windowID: 33),
              targetHolder.readLine(timeout: 3) == "ACQUIRED",
              let nextLegacy = startChild(mode: "legacy", scope: scope, identity: target, windowID: 34) else {
            check("new target lease starts", false)
            return
        }
        defer { targetHolder.releaseAndWait(); nextLegacy.releaseAndWait() }
        let legacyWaited = nextLegacy.readLine(timeout: 0.2) == nil
        targetHolder.releaseAndWait()
        check("new shared input lease and old exclusive Helper block each other",
              targetWaited && targetResumed && legacyWaited
              && nextLegacy.readLine(timeout: 3) == "ACQUIRED")
    }

    private static func testGlobalExclusiveWaitsForEveryTarget() {
        let scope = uniqueScope()
        let first = makeIdentity(pid: 801, seconds: 1_700_000_005, microseconds: 5)
        let second = makeIdentity(pid: 802, seconds: 1_700_000_006, microseconds: 6)
        defer { removeLockFiles(scope: scope, identities: [first, second]) }
        guard let a = startChild(mode: "target", scope: scope, identity: first, windowID: 41),
              a.readLine(timeout: 3) == "ACQUIRED",
              let b = startChild(mode: "target", scope: scope, identity: second, windowID: 42),
              b.readLine(timeout: 3) == "ACQUIRED",
              let global = startChild(mode: "global", scope: scope, identity: first, windowID: 0) else {
            check("global exclusion clients start", false)
            return
        }
        defer { a.releaseAndWait(); b.releaseAndWait(); global.releaseAndWait() }
        let waitedForBoth = global.readLine(timeout: 0.2) == nil
        a.releaseAndWait()
        let stillWaitedForSecond = global.readLine(timeout: 0.2) == nil
        b.releaseAndWait()
        check("global exclusive waits for every target lease", waitedForBoth && stillWaitedForSecond
              && global.readLine(timeout: 3) == "ACQUIRED")
    }

    private static func testTimeoutAndCancellationReleaseSharedLease() {
        let scope = uniqueScope()
        let target = makeIdentity(pid: 901, seconds: 1_700_000_007, microseconds: 7)
        let cancelledTarget = makeIdentity(pid: 902, seconds: 1_700_000_008, microseconds: 8)
        defer { removeLockFiles(scope: scope, identities: [target, cancelledTarget]) }
        guard let blocker = startChild(mode: "target-only", scope: scope, identity: target, windowID: 51),
              blocker.readLine(timeout: 3) == "ACQUIRED" else {
            check("target-only lock blocker starts", false)
            return
        }
        defer { blocker.releaseAndWait() }

        let timedOut = (try? TargetProcessScheduler(globalLockName: scope).acquire(
            target, timeout: 0.2, cancellation: Cancellation())) == nil
        let legacyAfterTimeout = tryStartGlobal(scope: scope, identity: target)
        let timeoutReleased = legacyAfterTimeout?.readLine(timeout: 1) == "ACQUIRED"
        legacyAfterTimeout?.releaseAndWait()

        let stopStarted = Date()
        let stoppedEarly = (try? TargetProcessScheduler(globalLockName: scope).acquire(
            target, timeout: 5, cancellation: Cancellation(), stopWaiting: { true })) == nil
            && Date().timeIntervalSince(stopStarted) < 2
        let legacyAfterStop = tryStartGlobal(scope: scope, identity: target)
        let stopReleased = legacyAfterStop?.readLine(timeout: 1) == "ACQUIRED"
        legacyAfterStop?.releaseAndWait()
        check("a wait told to stop gives up early and releases the shared input lease",
              stoppedEarly && stopReleased)

        guard let cancelBlocker = startChild(mode: "target-only", scope: scope,
                                             identity: cancelledTarget, windowID: 52),
              cancelBlocker.readLine(timeout: 3) == "ACQUIRED" else {
            check("cancellation target blocker starts", false)
            return
        }
        defer { cancelBlocker.releaseAndWait() }
        let cancellation = Cancellation()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { cancellation.cancel() }
        var cancelled = false
        do {
            _ = try TargetProcessScheduler(globalLockName: scope).acquire(
                cancelledTarget, timeout: 3, cancellation: cancellation)
        } catch is CancelledError {
            cancelled = true
        } catch {
            cancelled = false
        }
        let legacyAfterCancel = tryStartGlobal(scope: scope, identity: cancelledTarget)
        let cancellationReleased = legacyAfterCancel?.readLine(timeout: 1) == "ACQUIRED"
        legacyAfterCancel?.releaseAndWait()
        check("timeout and cancellation release the shared input lease",
              timedOut && timeoutReleased && cancelled && cancellationReleased)
    }

    private static func testChildExitReleasesTargetLease() {
        let scope = uniqueScope()
        let target = makeIdentity(pid: 1_001, seconds: 1_700_000_009, microseconds: 9)
        defer { removeLockFiles(scope: scope, identities: [target]) }
        guard let child = startChild(mode: "target", scope: scope, identity: target, windowID: 61),
              child.readLine(timeout: 3) == "ACQUIRED" else {
            check("target Helper child starts", false)
            return
        }
        child.terminateAndWait()
        do {
            let recovered = try TargetProcessScheduler(globalLockName: scope).acquire(
                target, timeout: 2, cancellation: Cancellation())
            check("Helper process exit releases shared and target leases", recovered != nil)
            recovered?.release()
        } catch {
            check("Helper process exit releases shared and target leases: \(error)", false)
        }
    }

    private static func testCrossProcessGenerationInvalidation() {
        let scope = uniqueScope()
        let directory = temporaryGenerationDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
            removeLockFiles(scope: scope, identities: [
                makeIdentity(pid: 1_101, seconds: 1_700_000_011, microseconds: 11),
                makeIdentity(pid: 1_102, seconds: 1_700_000_012, microseconds: 12)
            ])
        }
        let first = makeIdentity(pid: 1_101, seconds: 1_700_000_011, microseconds: 11)
        let second = makeIdentity(pid: 1_102, seconds: 1_700_000_012, microseconds: 12)
        let store = TargetProcessGenerationStore(directory: directory)
        do {
            let firstStamp = try store.observationStamp(for: first)
            let secondStamp = try store.observationStamp(for: second)
            var sessions = ComputerUseSessionRegistry<String>()
            let registered = sessions.register("local-token", screenshotID: "token-a",
                                               estimatedBytes: 1, now: 1,
                                               generationStamp: firstStamp)
            guard let child = startGenerationChild(mode: "target-bump", scope: scope,
                                                  directory: directory, identity: first),
                  child.readLine(timeout: 3) == "BUMPED" else {
                check("synthetic Helper bumps target generation", false)
                return
            }
            let reasonBeforeRelease = TargetProcessObservationPolicy.staleReason(firstStamp, using: store)
            child.releaseAndWait()
            check("a stale observation names the real cause",
                  reasonBeforeRelease.contains("tried another action") && !reasonBeforeRelease.contains("relaunched")
                    && TargetProcessObservationPolicy.staleReason(secondStamp, using: store).contains("quit or relaunched")
                    && TargetProcessObservationPolicy.staleReason(nil, using: store).contains("no longer be matched"))
            let firstIsStale = try !store.isCurrent(firstStamp)
            let secondRemainsCurrent = try store.isCurrent(secondStamp)
            let staleTokenRejected = sessions.lookup(
                "token-a", now: 2,
                isGenerationCurrent: { (try? store.isCurrent($0)) == true }) == nil
            let staleRefRejected = try !TargetProcessObservationPolicy.accepts(
                firstStamp, for: first, using: store)
            let reusedPID = makeIdentity(pid: first.pid, seconds: first.processStartSeconds + 1,
                                         microseconds: first.processStartMicroseconds)
            let reusedPIDRejected = try !TargetProcessObservationPolicy.accepts(
                firstStamp, for: reusedPID, using: store)
            check("cross-process target mutation rejects its screenshot token and AX stamp",
                  registered && firstIsStale && staleTokenRejected && staleRefRejected)
            check("another process remains current and PID reuse fails closed",
                  secondRemainsCurrent && reusedPIDRejected)

            let currentFirst = try store.observationStamp(for: first)
            let currentSecond = try store.observationStamp(for: second)
            guard let globalWriter = startGenerationChild(mode: "global-bump", scope: scope,
                                                         directory: directory, identity: first),
                  globalWriter.readLine(timeout: 3) == "BUMPED" else {
                check("synthetic global Helper bumps epoch", false)
                return
            }
            globalWriter.releaseAndWait()
            check("global epoch invalidates observations from every target",
                  try !store.isCurrent(currentFirst) && !store.isCurrent(currentSecond))

            let legacyStamp = try store.observationStamp(for: first)
            guard let legacy = startChild(mode: "legacy", scope: scope, identity: first, windowID: 71),
                  legacy.readLine(timeout: 3) == "ACQUIRED" else {
                check("legacy Helper lock fixture starts", false)
                return
            }
            legacy.releaseAndWait()
            check("legacy exclusive flock stays compatible but does not publish a generation",
                  try store.isCurrent(legacyStamp))
        } catch {
            check("cross-process generation protocol: \(error)", false)
        }
    }

    private static func testGenerationCancellationAndCorruptionFailClosed() {
        let scope = uniqueScope()
        let directory = temporaryGenerationDirectory()
        let identity = makeIdentity(pid: 1_201, seconds: 1_700_000_013, microseconds: 13)
        defer {
            try? FileManager.default.removeItem(at: directory)
            removeLockFiles(scope: scope, identities: [identity])
        }
        let store = TargetProcessGenerationStore(directory: directory)
        do {
            let stamp = try store.observationStamp(for: identity)
            guard let blocker = startChild(mode: "target-only", scope: scope,
                                           identity: identity, windowID: 81),
                  blocker.readLine(timeout: 3) == "ACQUIRED" else {
                check("target cancellation blocker starts", false)
                return
            }
            let cancellation = Cancellation()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { cancellation.cancel() }
            var cancelled = false
            do {
                _ = try TargetProcessScheduler(globalLockName: scope,
                                              generationDirectory: directory).acquire(
                    identity, timeout: 2, cancellation: cancellation)
            } catch is CancelledError {
                cancelled = true
            }
            let inputProbe = SharedLock(scope)
            let releasedInputLease = try inputProbe.tryLock()
            if releasedInputLease { inputProbe.unlock() }
            let unchanged = try store.isCurrent(stamp)
            blocker.releaseAndWait()
            check("cancelled target wait releases its shared lease without bumping generation",
                  cancelled && releasedInputLease && unchanged)

            let corruptURL = store.metadataURL(for: identity)
            try Data("not-a-generation-record\n".utf8).write(to: corruptURL)
            _ = chmod(corruptURL.path, 0o600)
            var rejected = false
            do { _ = try store.observationStamp(for: identity) }
            catch { rejected = true }
            check("corrupt generation metadata fails closed", rejected)

            let unsafeIdentity = makeIdentity(pid: 1_203, seconds: 1_700_000_015, microseconds: 15)
            let unsafeStamp = try store.observationStamp(for: unsafeIdentity)
            _ = chmod(store.metadataURL(for: unsafeIdentity).path, 0o644)
            var unsafeRejected = false
            do { _ = try store.isCurrent(unsafeStamp) }
            catch { unsafeRejected = true }
            check("owner-readable-only metadata permissions are required", unsafeRejected)

            let missingIdentity = makeIdentity(pid: 1_202, seconds: 1_700_000_014, microseconds: 14)
            let missingStamp = try store.observationStamp(for: missingIdentity)
            try FileManager.default.removeItem(at: store.metadataURL(for: missingIdentity))
            var missingRejected = false
            do { _ = try store.isCurrent(missingStamp) }
            catch { missingRejected = true }
            check("missing generation metadata rejects an existing observation", missingRejected)

            let unseenIdentity = makeIdentity(pid: 1_204, seconds: 1_700_000_016, microseconds: 16)
            var unseenFailure: ToolFailure?
            do { try store.advanceTargetGeneration(for: unseenIdentity) }
            catch { unseenFailure = error as? ToolFailure }
            check("an app nobody looked at yet asks for a look instead of reporting a setup problem",
                  unseenFailure?.kind == .staleScreenshot
                    && unseenFailure?.localizedDescription.contains("Look at it first") == true
                    && !FileManager.default.fileExists(atPath: store.metadataURL(for: unseenIdentity).path))
        } catch {
            check("generation cancellation/corruption fixtures: \(error)", false)
        }
    }

    private static func temporaryGenerationDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-control-generation-tests-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        catch { fatalError("Could not create isolated generation fixture: \(error)") }
        return directory
    }

    private static func route(_ tool: String, _ arguments: [String: Any],
                              mutatingMenuOperation: Bool = false) -> TargetProcessRouteCandidate? {
        TargetProcessRoutePolicy.candidate(tool: tool, arguments: arguments,
                                           mutatingMenuOperation: mutatingMenuOperation)
    }

    private static func makeIdentity(pid: Int32, seconds: Int64, microseconds: Int32,
                                     bundle: String = "org.example.fixture") -> TargetProcessIdentity {
        guard let identity = TargetProcessIdentity(bundleIdentifier: bundle, pid: pid,
                                                   processStartSeconds: seconds,
                                                   processStartMicroseconds: microseconds) else {
            fatalError("Invalid synthetic process identity")
        }
        return identity
    }

    private static func uniqueScope() -> String { "scheduler-\(UUID().uuidString)" }

    private static func removeLockFiles(scope: String, identities: [TargetProcessIdentity]) {
        let names = [scope] + identities.map(\.lockName)
        for name in names {
            try? FileManager.default.removeItem(at: SharedLock.sharedFileURL("mac-control-\(name).lock"))
        }
    }

    private static func tryStartGlobal(scope: String, identity: TargetProcessIdentity) -> SchedulerChild? {
        startChild(mode: "legacy", scope: scope, identity: identity, windowID: 0)
    }

    private static func startChild(mode: String, scope: String,
                                   identity: TargetProcessIdentity, windowID: Int) -> SchedulerChild? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        process.arguments = [
            "--scheduler-child", mode, scope, identity.bundleIdentifier,
            String(identity.pid), String(identity.processStartSeconds),
            String(identity.processStartMicroseconds), String(windowID)
        ]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            return SchedulerChild(process: process, input: input, output: output)
        } catch {
            check("start synthetic client process: \(error)", false)
            return nil
        }
    }

    private static func startGenerationChild(mode: String, scope: String,
                                             directory: URL,
                                             identity: TargetProcessIdentity) -> SchedulerChild? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        process.arguments = ["--generation-child", mode, scope, directory.path,
                             identity.bundleIdentifier, String(identity.pid),
                             String(identity.processStartSeconds),
                             String(identity.processStartMicroseconds)]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            return SchedulerChild(process: process, input: input, output: output)
        } catch {
            check("start synthetic generation process: \(error)", false)
            return nil
        }
    }

    private static func runChild(_ arguments: [String]) -> Int32 {
        guard arguments.count == 7,
              let pid = Int32(arguments[3]),
              let seconds = Int64(arguments[4]),
              let microseconds = Int32(arguments[5]),
              let windowID = Int32(arguments[6]),
              let identity = TargetProcessIdentity(bundleIdentifier: arguments[2], pid: pid,
                                                   processStartSeconds: seconds,
                                                   processStartMicroseconds: microseconds) else {
            FileHandle.standardOutput.write(Data("ERROR invalid child arguments\n".utf8))
            return 2
        }
        _ = windowID // Deliberately excluded from process lock identity.
        let mode = arguments[0]
        let lock: SharedLock
        switch mode {
        case "target":
            guard let lease = try? TargetProcessScheduler(globalLockName: arguments[1]).acquire(
                identity, timeout: 10, cancellation: Cancellation()) else {
                FileHandle.standardOutput.write(Data("ERROR target lock timeout\n".utf8))
                return 3
            }
            return holdUntilInputCloses(release: { lease.release() })
        case "legacy", "global":
            lock = SharedLock(arguments[1])
        case "target-only":
            lock = SharedLock(identity.lockName)
        default:
            FileHandle.standardOutput.write(Data("ERROR unknown child mode\n".utf8))
            return 4
        }
        do {
            guard try lock.lock(timeout: 10, cancellation: Cancellation()) else {
                FileHandle.standardOutput.write(Data("ERROR lock timeout\n".utf8))
                return 5
            }
            return holdUntilInputCloses(release: { lock.unlock() })
        } catch {
            FileHandle.standardOutput.write(Data("ERROR \(error)\n".utf8))
            return 6
        }
    }

    private static func runGenerationChild(_ arguments: [String]) -> Int32 {
        guard arguments.count == 7,
              let pid = Int32(arguments[4]),
              let seconds = Int64(arguments[5]),
              let microseconds = Int32(arguments[6]),
              let identity = TargetProcessIdentity(bundleIdentifier: arguments[3], pid: pid,
                                                   processStartSeconds: seconds,
                                                   processStartMicroseconds: microseconds) else {
            FileHandle.standardOutput.write(Data("ERROR invalid generation child arguments\n".utf8))
            return 2
        }
        let mode = arguments[0]
        let scope = arguments[1]
        let store = TargetProcessGenerationStore(directory: URL(fileURLWithPath: arguments[2], isDirectory: true))
        do {
            if mode == "target-bump" {
                guard let lease = try TargetProcessScheduler(globalLockName: scope,
                                                             generationDirectory: URL(fileURLWithPath: arguments[2], isDirectory: true))
                    .acquire(identity, timeout: 3, cancellation: Cancellation()) else { return 3 }
                defer { lease.release() }
                try store.advanceTargetGeneration(for: identity)
            } else if mode == "global-bump" {
                let lock = SharedLock(scope)
                guard try lock.lock(timeout: 3, cancellation: Cancellation()) else { return 4 }
                defer { lock.unlock() }
                try store.advanceGlobalEpoch()
            } else {
                return 5
            }
            FileHandle.standardOutput.write(Data("BUMPED\n".utf8))
            return 0
        } catch {
            FileHandle.standardOutput.write(Data("ERROR \(error)\n".utf8))
            return 6
        }
    }

    private static func holdUntilInputCloses(release: () -> Void) -> Int32 {
        FileHandle.standardOutput.write(Data("ACQUIRED\n".utf8))
        _ = FileHandle.standardInput.readDataToEndOfFile()
        release()
        return 0
    }
}
