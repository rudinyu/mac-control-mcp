import Foundation

@main
struct AppApprovalTests {
    static var failures = 0
    static func check(_ name: String, _ passed: Bool) {
        print(passed ? "PASS" : "FAIL", name)
        if !passed { failures += 1 }
    }

    static let me = ActivityProcess.current!
    static let other = ActivityProcess(pid: 1, startSeconds: 1, startMicroseconds: 0)
    static let notes = AppApprovalTarget(bundleID: "com.apple.Notes")!
    static let mail = AppApprovalTarget(bundleID: "com.apple.mail")!

    static func main() throws {
        decisions()
        policies()
        routes()
        try storage()
        form()
        lasting()
        controlReturn()
        try controlReturnFiles()
        oneTimeCodes()
        matching()
        print(failures == 0 ? "OK" : "FAILED \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    static func decisions() {
        var answers = AppApprovals()
        check("nothing is allowed at first", answers.decision(notes, for: me) == .undecided && answers.decision(.screen, for: me) == .undecided)
        answers.record(.session, target: notes, process: me)
        check("a session answer is for that agent only", answers.decision(notes, for: me) == .allowed && answers.decision(notes, for: other) == .undecided)
        check("one app says nothing of another", answers.decision(mail, for: me) == .undecided && answers.decision(.screen, for: me) == .undecided)
        answers.setAllowsAlways(true)
        answers.record(.always, target: mail, process: me)
        check("always is for every agent", answers.decision(mail, for: other) == .allowed)
        answers.record(.deny, target: mail, process: me)
        check("a refusal wins for that agent", answers.decision(mail, for: me) == .denied && answers.decision(mail, for: other) == .allowed)
        answers.record(.session, target: .screen, process: me)
        check("the whole screen includes other apps", answers.decision(AppApprovalTarget(bundleID: "a.b")!, for: me) == .allowed)
        check("but not a refused one", answers.decision(mail, for: me) == .denied)
        answers.removeEndedSessions { $0 != me }
        check("session answers end with the agent", answers.decision(notes, for: me) == .undecided && answers.decision(mail, for: me) == .allowed)
        answers.forget(mail)
        check("an answer can be taken back", answers.decision(mail, for: other) == .undecided)
        check("letter case does not matter", AppApprovalTarget(bundleID: "COM.APPLE.notes") == notes)
        check("an app without an identifier is no target", AppApprovalTarget(bundleID: nil) == nil && AppApprovalTarget(bundleID: "x") == nil)
        for id in ["tw.com.eaman.MacControl", "tw.com.eaman.MacControl.control"] {
            let own = AppApprovalTarget(bundleID: id)!
            var answers = AppApprovals()
            answers.setAllowsAlways(true)
            answers.record(.always, target: own, process: me)
            answers.record(.always, target: .screen, process: me)
            check("agents never use \(id)", answers.decision(own, for: me) == .denied && answers.isValid)
        }
    }

    static func controlReturn() {
        let pause = UserHandoffState(isPaused: true, epoch: UUID())
        let ready = ControlReturnConditions(isTurnedOn: true, pause: pause, askedEpoch: pause.epoch, pauseIsConfirmed: true, idleSeconds: 60,
                                            curtainIsOff: true, screenIsLocked: false, clientIsTrusted: true, hasOlderHelper: false)
        func problem(_ change: (inout ControlReturnConditions) -> Void) -> ControlReturnProblem? {
            var conditions = ready
            change(&conditions)
            return conditions.problem
        }
        check("control returns when nothing stands against it", ready.problem == nil)
        check("not when turned off", problem { $0.isTurnedOn = false } == .turnedOff)
        check("not for another pause", problem { $0.askedEpoch = UUID() } == .pauseChanged)
        check("not without a pause", problem { $0.pause = UserHandoffState(isPaused: false, epoch: pause.epoch) } == .pauseChanged)
        check("not before the pause is confirmed", problem { $0.pauseIsConfirmed = false } == .unconfirmed)
        check("not while someone uses the Mac", problem { $0.idleSeconds = 59 } == .macInUse)
        check("not when use is unknown", problem { $0.idleSeconds = .nan } == .macInUse)
        check("not behind the curtain", problem { $0.curtainIsOff = false } == .curtain)
        check("not on a locked screen", problem { $0.screenIsLocked = true } == .screenLocked)
        check("not for an unknown client", problem { $0.clientIsTrusted = false } == .untrustedClient)
        check("not with an older Helper", problem { $0.hasOlderHelper = true } == .olderHelper)

        // Helper 9, client 8, app 7.
        func trusted(_ parents: [Int32: Int32], _ teams: [Int32: String], programs: [Int32: String] = [:], app: Int32 = 7) -> Bool {
            ControlReturnClient.signedChain(from: 9, parent: { parents[$0] }, signature: { pid in teams[pid].map { .init(team: $0, program: programs[pid] ?? "\(pid)") } }, isApp: { $0 == app }) != nil
        }
        check("an app's own client is trusted", trusted([9: 8, 8: 7, 7: 1], [8: "A", 7: "A"]))
        check("the app itself is trusted", trusted([9: 7, 7: 1], [7: "A"]))
        check("a script is not", !trusted([9: 8, 8: 7, 7: 1], [7: "A"]))
        check("nor a client that a shell started", !trusted([9: 8, 8: 6, 6: 7, 7: 1], [8: "A", 7: "A"]))
        check("nor another developer's program", !trusted([9: 8, 8: 7, 7: 1], [8: "B", 7: "A"]))
        check("nor a client started inside another", !trusted([9: 8, 8: 6, 6: 7, 7: 1], [8: "A", 6: "A", 7: "A"], programs: [8: "client", 6: "client"]))
        check("while different programs of one app are", trusted([9: 8, 8: 6, 6: 7, 7: 1], [8: "A", 6: "A", 7: "A"]))
        check("nor a client without an app", !trusted([9: 8, 8: 1], [8: "A"]))
        check("nor an endless chain", !trusted([9: 8, 8: 8], [8: "A"]))
        check("nor this test", !ControlReturnClient.isTrusted(me) && !ControlReturnClient.isOwnHelper(me))

        var questions = ControlReturnQuestions()
        let first = UUID(), second = UUID()
        for _ in 0..<ControlReturnQuestions.maximum {
            check("an open question may be asked again", questions.mayAsk(about: first))
            questions.noteAsked()
        }
        check("but not without end", !questions.mayAsk(about: first))
        check("the next pause starts over", questions.mayAsk(about: second))
        questions.noteAsked()
        questions.noteDeclined()
        check("a refusal ends the questions", !questions.mayAsk(about: second))

        let form = ClientForm<ControlReturnAnswer>.controlReturn(ControlReturnChallenge(round: 1, options: ["012345", "678901"]))
        func accept(_ label: String) -> [String: Any] { ["action": "accept", "content": ["decision": label]] }
        check("the choices that return nothing come first", form.choices.map(\.label) == ["Stay Paused", "None of These", "012 345", "678 901"])
        check("a number is shown in two groups", form.choices.map(\.label).suffix(2) == ["012 345", "678 901"]
            && form.outcome(accept("012 345")) == .answered(.number("012345")))
        check("only an exact choice counts", form.outcome(accept("012345")) == .unusable && form.outcome(accept("yes")) == .unusable)
        check("anything else stays paused", form.outcome(accept("Stay Paused")) == .answered(.stayPaused) && form.outcome(accept("None of These")) == .answered(.noneMatch)
            && form.outcome(["action": "decline"]) == .answered(.stayPaused) && form.outcome(["action": "cancel"]) == .dismissed)

        var answers = AppApprovals()
        check("it is off at first", !answers.allowsControlReturn)
        answers.setAllowsControlReturn(true)
        check("turning it on approves no app", answers.allowsControlReturn && !answers.allowsAlways && answers.decision(notes, for: me) == .undecided)
    }

    static func oneTimeCodes() {
        // The published test values of RFC 6238 and RFC 4648.
        let secret = Data("12345678901234567890".utf8)
        let expected: [(TimeInterval, String)] = [(59, "287082"), (1_111_111_109, "081804"), (1_111_111_111, "050471"),
                                                  (1_234_567_890, "005924"), (2_000_000_000, "279037"), (20_000_000_000, "353130")]
        check("codes match the standard", expected.allSatisfy { OneTimeCode.code(secret: secret, step: OneTimeCode.step(at: Date(timeIntervalSince1970: $0.0))) == $0.1 })
        check("text matches the standard", OneTimeCode.base32(Data("foobar".utf8)) == "MZXW6YTBOI" && OneTimeCode.base32(Data("foob".utf8)) == "MZXW6YQ"
            && OneTimeCode.base32(secret) == "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        let at = Date(timeIntervalSince1970: 59)
        check("only the code of this moment counts", OneTimeCode.isCurrent("287 082", secret: secret, at: at) && !OneTimeCode.isCurrent("287082", secret: secret, at: at.addingTimeInterval(1)) && !OneTimeCode.isCurrent("", secret: secret, at: at))
        check("the link names the account", OneTimeCode.link(secret: secret, account: "Mac & 1").hasPrefix("otpauth://totp/MacControl:Mac%20&%201?secret=GEZDGNBV"))
    }

    static func matching() {
        let secret = Data("12345678901234567890".utf8)
        let start = Date(timeIntervalSince1970: 2_000_000_010) // a code has just begun
        let epoch = UUID()
        func request(_ step: ControlReturnRequest.Step = .begin, id: UUID = UUID(), process: ActivityProcess = me, epoch asked: UUID? = nil) -> ControlReturnRequest {
            ControlReturnRequest(id: id, turn: 1, process: process, epoch: asked ?? epoch, sentAt: start, step: step)
        }
        func code(_ now: Date) -> String { OneTimeCode.code(secret: secret, step: OneTimeCode.step(at: now)) }
        func started(_ first: ControlReturnRequest) -> ControlReturnMatching {
            var matching = ControlReturnMatching(now: start.addingTimeInterval(-60))
            check("an attempt starts", matching.begin(first, secret: secret, now: start) == nil)
            return matching
        }
        let first = request()
        var matching = started(first)
        guard let one = matching.due(now: start)?.challenge else { return check("numbers appear at once", false) }
        check("ten different numbers hold the right one", Set(one.options).count == 10 && one.options.contains(code(start)) && one.options.allSatisfy { $0.count == 6 })
        check("they are shown once", matching.due(now: start) == nil)
        check("one match is not enough", matching.answer(first, choice: code(start), secret: secret, now: start.addingTimeInterval(5)) == .next)
        check("the second number waits for the phone", matching.due(now: start.addingTimeInterval(29)) == nil)
        let later = start.addingTimeInterval(30)
        guard let two = matching.due(now: later)?.challenge else { return check("the second numbers appear", false) }
        check("it is another number", two.round == 2 && two.options.contains(code(later)))
        var guessed = matching, repeated = matching, late = matching
        check("two matches are", matching.answer(first, choice: code(later), secret: secret, now: later.addingTimeInterval(5)) == .matched)
        check("and count once", matching.answer(first, choice: code(later), secret: secret, now: later.addingTimeInterval(6)) == .expired)
        check("a wrong number ends it", guessed.answer(first, choice: two.options.first { $0 != code(later) }, secret: secret, now: later) == .wrong
            && guessed.answer(first, choice: code(later), secret: secret, now: later) == .expired)
        check("the first number does not count again", repeated.answer(first, choice: code(start), secret: secret, now: later) == .wrong)
        check("nor does a late answer", late.answer(first, choice: code(later), secret: secret, now: later.addingTimeInterval(131)) == .expired)

        var other = started(first)
        check("an answer before the numbers does not count", other.answer(first, choice: code(start), secret: secret, now: start) == .expired)
        other = started(first)
        _ = other.due(now: start)
        check("nor one from another attempt", other.answer(request(), choice: code(start), secret: secret, now: start) == .expired)
        check("nor one from another process", other.answer(request(id: first.id, process: Self.other), choice: code(start), secret: secret, now: start) == .expired)
        other = started(first)
        check("another agent waits", other.begin(request(process: Self.other), secret: secret, now: start) == .busy)
        var abandoned = other
        check("but not for one that ended", abandoned.begin(request(process: Self.other), secret: secret, now: start, isRunning: { _ in false }) == nil)
        other.stop(first)
        check("until the first one stops", other.begin(request(process: Self.other), secret: secret, now: start) == nil)
        check("and gets no second set for the same code", other.due(now: start.addingTimeInterval(29)) == nil
            && other.due(now: start.addingTimeInterval(30))?.challenge.options.contains(code(start.addingTimeInterval(30))) == true)

        var ending = ControlReturnMatching(now: start.addingTimeInterval(-60))
        _ = ending.begin(first, secret: secret, now: start.addingTimeInterval(20))
        check("a code about to change is skipped", ending.due(now: start.addingTimeInterval(20)) == nil && ending.due(now: start.addingTimeInterval(30)) != nil)

        var refreshed = started(first)
        var now = start
        for _ in 0..<ControlReturnMatching.maximumRefreshes {
            _ = refreshed.due(now: now)
            check("no match shows new numbers", refreshed.answer(first, choice: nil, secret: secret, now: now) == .next)
            now += 30
        }
        _ = refreshed.due(now: now)
        check("but not without end", refreshed.answer(first, choice: nil, secret: secret, now: now) == .expired)

        var many = ControlReturnMatching(now: start.addingTimeInterval(-60))
        for _ in 0..<ControlReturnMatching.maximumAttempts { check("an attempt is allowed", many.begin(request(), secret: secret, now: start) == nil) }
        check("a pause allows only a few attempts", many.begin(request(), secret: secret, now: start) == .tooManyAttempts)
        check("the next pause allows more", many.begin(request(epoch: UUID()), secret: secret, now: start) == nil)
    }

    static func controlReturnFiles() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("control-return-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        func request(_ process: ActivityProcess = me, age: TimeInterval = 0) -> ControlReturnRequest {
            ControlReturnRequest(id: UUID(), turn: 1, process: process, epoch: UUID(), sentAt: Date().addingTimeInterval(-age), step: .begin)
        }
        let sent = request()
        try ControlReturnStore.send(sent, at: base)
        check("a request arrives once", ControlReturnStore.takeRequests(at: base).map(\.id) == [sent.id] && ControlReturnStore.takeRequests(at: base).isEmpty)
        try ControlReturnStore.send(request(age: 20), at: base)
        check("an old answer is dropped", ControlReturnStore.takeRequests(at: base).isEmpty && ControlReturnStore.takeRequests(at: base, now: Date().addingTimeInterval(-20)).isEmpty)
        try ControlReturnStore.send(request(other), at: base)
        check("so is one from a Helper that ended", ControlReturnStore.takeRequests(at: base).isEmpty)
        try ControlReturnStore.reply(ControlReturnReply(id: sent.id, turn: 1, process: me, result: .problem(.macInUse)), at: base)
        check("the reply reaches its request only", ControlReturnStore.reply(to: sent, at: base)?.result == .problem(.macInUse)
            && ControlReturnStore.reply(to: request(), at: base) == nil)
        try ControlReturnStore.send(sent, at: base)
        check("a new request clears an old reply", ControlReturnStore.reply(to: sent, at: base) == nil)
        ControlReturnStore.withdraw(for: me, at: base)
        check("a request can be withdrawn", ControlReturnStore.takeRequests(at: base).isEmpty)
    }

    static func policies() {
        var answers = AppApprovals()
        func allows(_ id: String?, _ operation: AppAccessPolicyOperation = .foregroundInput) -> Bool {
            answers.policy(for: me).allows(bundleIdentifier: id, operation: operation)
        }
        check("no answer allows nothing", !allows("com.apple.Notes") && !allows("com.apple.Notes", .observation) && !allows(nil))
        check("nor a display capture", !AppAccessPolicyEnforcement.allowsNamedCapture(answers.policy(for: me), bundleIdentifier: nil, isDisplayWide: true))
        answers.record(.session, target: notes, process: me)
        check("an approved app allows every operation", allows("com.apple.Notes") && allows("com.apple.Notes", .observation) && allows("com.apple.Notes", .backgroundInput))
        check("and nothing else", !allows("com.apple.mail", .observation) && !allows(nil, .observation))
        answers.setAllowsAlways(true)
        answers.record(.always, target: notes, process: me)
        answers.record(.deny, target: notes, process: me)
        check("a refusal is enforced by every tool", !allows("com.apple.Notes", .observation))
        answers.record(.session, target: .screen, process: me)
        check("the whole screen allows display captures", AppAccessPolicyEnforcement.allowsNamedCapture(answers.policy(for: me), bundleIdentifier: nil, isDisplayWide: true))
    }

    static func routes() {
        func route(_ tool: String, _ arguments: [String: Any] = [:]) -> AppApprovalRoute { .resolve(tool: tool, arguments: arguments) }
        check("status needs no approval", route("mac_status") == .none && route("mac_curtain_enable") == .none && route("mac_request_control_return") == .none)
        check("a display image needs the screen", route("mac_screenshot") == .screen && route("mac_screenshot", ["app": "Notes"]) == .screen
                && route("mac_screenshot", ["app": "Notes", "background": false]) == .screen && route("mac_screenshot_markup") == .screen)
        check("a background window image needs its app", route("mac_screenshot", ["app": "Notes", "background": true]) == .named)
        check("recording needs the screen", route("mac_record_start") == .screen)
        check("listing every window needs the screen", route("mac_window", ["action": "list"]) == .screen
                && route("mac_window", ["action": "list", "app": "Notes"]) == .named && route("mac_window", ["action": "move", "window": "a.1"]) == .named)
        check("a pointer without an app needs the screen", route("mac_mouse") == .screen && route("mac_scroll") == .screen && route("mac_scroll", ["app": "Notes"]) == .named)
        check("foreground coordinates need the screen", route("mac_mouse", ["app": "Notes"]) == .screen && route("mac_mouse", ["app": "Notes", "background": true]) == .named)
        check("typing without an app needs the front app", route("mac_type_text") == .frontmostApp && route("mac_key") == .frontmostApp)
        check("reading without an app needs the front app", route("mac_ui_tree") == .frontmostApp && route("mac_find", ["root": "a.1"]) == .named)
        check("launching needs the launched app", route("mac_launch_app", ["bundle_id": " com.apple.Notes "]) == .bundle("com.apple.Notes"))
        check("moving a window needs its app", route("mac_agent_display", ["action": "move", "bundle_id": "a.b"]) == .bundle("a.b"))
        check("browser tools need the browser", route("mac_browser_snapshot", ["browser": "chrome"]) == .browser("chrome"))
        check("an unknown tool needs approval too", route("mac_future_tool") == .frontmostApp)
    }

    static func lasting() {
        var answers = AppApprovals()
        answers.record(.always, target: notes, process: me)
        check("without the option an answer is for the session", answers.always.isEmpty && answers.decision(notes, for: me) == .allowed && answers.decision(notes, for: other) == .undecided)
        check("and only the session is offered", AppApprovalForm(target: notes, appName: nil, offersAlways: false).choices.map(\.answer) == [.session, .deny])
        let old = try? JSONDecoder().decode(AppApprovals.self, from: Data(#"{"version":1,"sessions":[],"always":[{"bundleID":"com.apple.notes"}]}"#.utf8))
        check("a lasting answer from an older version no longer counts", old != nil && old?.decision(notes, for: me) == .undecided && old?.allowsAlways == false)
        answers.setAllowsAlways(true)
        answers.record(.always, target: mail, process: me)
        check("with the option it lasts", answers.decision(mail, for: other) == .allowed)
        answers.setAllowsAlways(false)
        answers.setAllowsAlways(true)
        check("turning the option off removes lasting answers", answers.decision(mail, for: other) == .undecided)
    }

    static func form() {
        func supports(_ capabilities: [String: Any]) -> Bool { AppApprovalForm.isSupported(initializeParams: ["capabilities": capabilities]) }
        check("a client that declares forms is asked", supports(["elicitation": ["form": [:] as [String: Any], "url": [:] as [String: Any]]]) && supports(["elicitation": [:] as [String: Any]]))
        check("others are not", !supports([:]) && !supports(["elicitation": ["url": [:] as [String: Any]]]) && !AppApprovalForm.isSupported(initializeParams: [:]))
        let desktop = "com.anthropic.claudefordesktop"
        check("Claude Code in Claude Desktop hides its questions", AppApprovalForm.isHidden(clientName: "claude-code", hostBundleID: desktop))
        check("Claude Code in a terminal shows them", !AppApprovalForm.isHidden(clientName: "claude-code", hostBundleID: "com.apple.Terminal") && !AppApprovalForm.isHidden(clientName: "claude-code", hostBundleID: nil))
        check("other clients in Claude Desktop show them", !AppApprovalForm.isHidden(clientName: "approval-test", hostBundleID: desktop))
        let form = AppApprovalForm(target: notes, appName: "Notes", offersAlways: true)
        check("the question is valid JSON", JSONSerialization.isValidJSONObject(form.parameters))
        check("it names the app and its bundle ID", form.message.contains("Notes") && form.message.contains("com.apple.notes"))
        check("it warns about apps that run commands", AppApprovalForm(target: AppApprovalTarget(bundleID: "com.apple.Terminal")!, appName: nil, offersAlways: false).message.contains("run commands") && !form.message.contains("run commands"))
        check("a choice is taken", form.outcome(["action": "accept", "content": ["decision": "Always Allow"]]) == .answered(.always))
        check("declining refuses", form.outcome(["action": "decline"]) == .answered(.deny))
        check("closing answers nothing", form.outcome(["action": "cancel"]) == .dismissed)
        for result in [[:], ["action": "accept"], ["action": "accept", "content": ["decision": "always allow"]], ["action": "accept", "content": ["decision": true]]] as [[String: Any]] {
            check("an unclear answer allows nothing", form.outcome(result) == .unusable)
        }
    }

    static func storage() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("app-approval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        func isManaged(_ state: AppAccessPolicyStoreState) -> Bool { if case .managed = state { return true }; return false }
        func isUnavailable(_ state: AppAccessPolicyStoreState) -> Bool { if case .unavailable = state { return true }; return false }
        check("a new Mac allows nothing", isManaged(AppApprovalStore.policy(at: base)) && !AppApprovalStore.policy(at: base).allows(bundleIdentifier: "com.apple.Notes", operation: .observation))
        var answers = AppApprovals()
        answers.setAllowsAlways(true)
        answers.record(.always, target: notes, process: me)
        answers.record(.deny, target: mail, process: me)
        try AppApprovalStore.save(answers, at: base)
        check("answers are kept", try AppApprovalStore.read(at: base) == answers)
        check("the whole screen is stored without a bundle ID",
              try String(decoding: JSONEncoder().encode(AppApprovalTarget.screen), as: UTF8.self) == "{}")
        check("a Helper follows them", AppApprovalStore.policy(at: base).allows(bundleIdentifier: "com.apple.notes", operation: .backgroundInput))
        check("without a process identity nothing is allowed", isUnavailable(AppApprovalStore.policy(at: base, process: nil)))

        try AppApprovalStore.update(at: base) { $0.record(.session, target: mail, process: me) }
        check("an update keeps the other answers", try AppApprovalStore.read(at: base).decision(mail, for: me) == .allowed
              && AppApprovalStore.read(at: base).decision(notes, for: other) == .allowed)

        // A reset waits for an answer that is being saved, so that answer cannot write the forgotten ones back.
        let beforeReset = try AppApprovalStore.read(at: base)
        let saving = DispatchSemaphore(value: 0), resetDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            saving.wait()
            try? AppApprovalStore.reset(at: base)
            resetDone.signal()
        }
        try AppApprovalStore.update(at: base) { answers in
            saving.signal()
            usleep(200_000)
            answers.record(.session, target: mail, process: me)
        }
        check("a reset finishes", resetDone.wait(timeout: .now() + 5) == .success)
        check("a reset is not undone by a save in progress", try AppApprovalStore.read(at: base) == AppApprovals())
        try AppApprovalStore.save(beforeReset, at: base)

        let request = AppApprovalRequest(process: me, target: mail, client: "Test", askedAt: Date())
        try AppApprovalStore.ask(request, at: base)
        check("a question reaches the app", AppApprovalStore.requests(at: base).map(\.target) == [mail])
        check("an old question expires", AppApprovalStore.requests(at: base, now: Date().addingTimeInterval(AppApprovalRequest.expiresAfter + 1)).isEmpty)
        AppApprovalStore.withdraw(for: me, at: base)
        check("a question can be withdrawn", AppApprovalStore.requests(at: base).isEmpty)
        try AppApprovalStore.ask(AppApprovalRequest(process: other, target: mail, client: "Test", askedAt: Date()), at: base)
        check("a question from an ended agent is ignored", AppApprovalStore.requests(at: base).isEmpty)

        func shows(_ target: AppApprovalTarget, after seconds: TimeInterval = 0) -> Bool {
            AppApprovalStore.isShowingQuestion(target, at: base, now: Date().addingTimeInterval(seconds))
        }
        check("no app shows a question", !shows(notes))
        try AppApprovalStore.protect(AppApprovalHost(process: me, app: notes, askedAt: Date()), at: base)
        check("the client that shows a question is known", shows(notes) && !shows(mail))
        check("it is protected for as long as it may take", shows(notes, after: AppApprovalHost.waitSeconds) && !shows(notes, after: AppApprovalHost.waitSeconds + 31))
        AppApprovalStore.unprotect(for: me, at: base)
        check("it is free again afterwards", !shows(notes))
        try AppApprovalStore.protect(AppApprovalHost(process: other, app: notes, askedAt: Date()), at: base)
        check("an ended agent blocks no app", !shows(notes))

        let file = try CurtainIPCStore.directoryURL(baseDirectory: base, create: true)!.appendingPathComponent("app-approvals.json")
        try CurtainPrivateFile.writeAtomically(Data("{\"version\":1}".utf8), to: file)
        check("damaged answers allow nothing", isUnavailable(AppApprovalStore.policy(at: base)))
        try CurtainPrivateFile.writeAtomically(Data(#"{"version":1,"sessions":[],"always":[{"bundleID":"tw.com.eaman.maccontrol"}]}"#.utf8), to: file)
        check("a file that allows MacControl itself is refused", isUnavailable(AppApprovalStore.policy(at: base)))

        try AppAccessPolicyStore.save(try AppAccessPolicy(grantsByBundleIdentifier: [:]), at: base)
        check("a managed list takes over", isManaged(AppApprovalStore.policy(at: base)))
    }
}
