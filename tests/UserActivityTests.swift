import Darwin
import Foundation

@main
struct UserActivityTests {
    nonisolated(unsafe) static var failures = 0
    static func check(_ name: String, _ passed: Bool) {
        print("\(passed ? "PASS" : "FAIL") \(name)")
        if !passed { failures += 1 }
    }

    static func process(_ pid: Int32) -> ActivityProcess { ActivityProcess(pid: pid, startSeconds: 1, startMicroseconds: 0) }
    static let app = process(10), mail = process(20), editor = process(30), notes = process(40)

    static func main() throws {
        rules(); attribution(); routes(); observations(); scenarios()
        try storage(); try log()
        print(failures == 0 ? "OK" : "\(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }

    static func decide(_ record: UserActivityRecord, _ scope: UserActivityScope, seen: TimeInterval?, now: TimeInterval,
                       needsLook: Bool = true) -> UserActivityGate.Decision {
        UserActivityGate.decide(record, scope: scope, observedAt: seen, requiresObservation: needsLook, now: now)
    }

    static func rules() {
        var record = UserActivityRecord(writer: app, startedAt: 100, frontmost: editor)
        record.noteUse(of: [editor], at: 1000)
        check("another app keeps working while the person types", decide(record, .app(mail), seen: 990, now: 1000) == .allow)
        check("the app in use is left alone", decide(record, .app(editor), seen: 990, now: 1001) == .wait(seconds: 29))
        check("a look during use does not unlock the app", decide(record, .app(editor), seen: 1000.5, now: 1001) == .wait(seconds: 29))
        check("after the wait an old look is refused", decide(record, .app(editor), seen: 990, now: 1030) == .observeAgain)
        check("a look at the same instant is old", decide(record, .app(editor), seen: 1000, now: 1030) == .observeAgain)
        check("after the wait a new look works without any manual step", decide(record, .app(editor), seen: 1029, now: 1030) == .allow)
        check("the desktop waits for any use", decide(record, .desktop, seen: 1010, now: 1010) == .wait(seconds: 20))
        check("the idle desktop works after a new look", decide(record, .desktop, seen: 1029, now: 1031) == .allow)
        check("the idle desktop refuses an old look", decide(record, .desktop, seen: 990, now: 1031) == .observeAgain)
        check("a launch needs no look", decide(record, .desktop, seen: nil, now: 1031, needsLook: false) == .allow)
        check("a launch still waits for the person", decide(record, .desktop, seen: nil, now: 1001, needsLook: false) != .allow)
        check("calls that share nothing always run", decide(record, .none, seen: nil, now: 1000) == .allow)
        record.frontmost = mail
        check("an app left behind is free sooner", decide(record, .app(editor), seen: 1004, now: 1004) == .wait(seconds: 1))
        check("and then works after a new look", decide(record, .app(editor), seen: 1005, now: 1005) == .allow)
        check("an app in front that nobody used is free", decide(record, .app(mail), seen: 990, now: 1000) == .allow)
        check("a time ahead of the clock counts as use now", decide(record, .app(editor), seen: 2000, now: 900) == .wait(seconds: 5))
        check("an app used but never seen needs a look", decide(record, .app(editor), seen: nil, now: 1040) == .observeAgain)
        check("an app neither used nor seen is not out of date", decide(record, .app(notes), seen: nil, now: 1040) == .allow)
        check("a relaunched app is another process",
              decide(record, .app(ActivityProcess(pid: 30, startSeconds: 2, startMicroseconds: 0)), seen: 990, now: 1000) == .allow)
        record.noteUse(of: nil, at: 1100)
        check("use of an unknown app blocks every app", decide(record, .app(notes), seen: 1090, now: 1101) == .wait(seconds: 4))
        check("and makes every look old", decide(record, .app(notes), seen: 1090, now: 1106) == .observeAgain)
        check("a restarted MacControl.app makes older looks old",
              decide(UserActivityRecord(writer: app, startedAt: 500, frontmost: nil), .app(mail), seen: 400, now: 600) == .observeAgain)
        check("the clipboard waits for a pause", UserActivityGate.clipboardWait(record, now: 1102) == 3)
        check("the clipboard is free after it", UserActivityGate.clipboardWait(record, now: 1105) == nil)

        var full = UserActivityRecord(writer: app, startedAt: 0, frontmost: nil)
        for index in 0...UserActivityRecord.maximumApps { full.noteUse(of: [process(Int32(100 + index))], at: TimeInterval(10 + index)) }
        check("the record stays bounded", full.apps.count == UserActivityRecord.maximumApps)
        check("a forgotten app still counts as used", decide(full, .app(process(100)), seen: 9, now: 500) == .observeAgain)
        full.noteUse(of: [process(164)], at: 5)
        check("an older time never replaces a newer one", full.lastUse(of: process(164)) == 74 && full.lastActivity == 74)
    }

    static func attribution() {
        func used(_ input: LocalInputTimes, keys: [ActivityProcess?] = [], click: [ActivityProcess?] = []) -> UserActivityRecord {
            var record = UserActivityRecord(writer: app, startedAt: 0, frontmost: editor)
            record.noteInput(input, keyboardApps: keys, clickApps: click)
            return record
        }
        let moved = used(LocalInputTimes(pointer: 50), click: [mail])
        check("moving the pointer over an app does not use it", moved.apps.isEmpty && moved.unknownUntil == 0)
        check("moving the pointer uses the desktop", moved.lastActivity == 50)
        let typed = used(LocalInputTimes(keyboard: 50), keys: [editor, editor], click: [mail])
        check("keys use the app in front only", typed.lastUse(of: editor) == 50 && typed.lastUse(of: mail) == nil)
        let switched = used(LocalInputTimes(keyboard: 50), keys: [editor, mail])
        check("keys that switch apps use both", switched.lastUse(of: editor) == 50 && switched.lastUse(of: mail) == 50)
        let scrolled = used(LocalInputTimes(click: 50, pointer: 50), keys: [editor], click: [mail])
        check("scrolling a window behind uses that app only", scrolled.lastUse(of: mail) == 50 && scrolled.lastUse(of: editor) == nil)
        check("an unidentified app makes every app count", used(LocalInputTimes(keyboard: 50), keys: [editor, nil]).unknownUntil == 50)
        check("no owner under a click makes every app count", used(LocalInputTimes(click: 50)).unknownUntil == 50)

        func period(_ input: AgentInputPeriod.Input?, end: TimeInterval? = 12, app: ActivityProcess? = mail, any: Bool = false) -> AgentInputPeriod {
            AgentInputPeriod(start: 10, end: end, process: app, input: input, canActivateAnyApp: any)
        }
        func during(_ input: LocalInputTimes, _ period: AgentInputPeriod, keys: [ActivityProcess?] = [mail, mail],
                    click: [ActivityProcess?] = [mail]) -> UserActivityRecord {
            var record = UserActivityRecord(writer: app, startedAt: 0, frontmost: mail)
            record.noteInput(input, agentPeriods: [period], keyboardApps: keys, clickApps: click)
            return record
        }
        check("an agent's own key press is not the person's", during(LocalInputTimes(keyboard: 11), period(.keyboard)).lastActivity == 0)
        check("typing in another app during it is the person's",
              during(LocalInputTimes(keyboard: 11), period(.keyboard), keys: [mail, editor]).lastUse(of: editor) == 11)
        check("a click during an agent's typing is the person's", during(LocalInputTimes(click: 11, pointer: 11), period(.keyboard)).lastUse(of: mail) == 11)
        check("typing during an agent's click is the person's", during(LocalInputTimes(keyboard: 11), period(.pointer)).lastUse(of: mail) == 11)
        check("a click elsewhere during an agent's click is the person's",
              during(LocalInputTimes(click: 11), period(.pointer), click: [notes]).lastUse(of: notes) == 11)
        check("work without real input never hides the person's", during(LocalInputTimes(keyboard: 11), period(nil)).lastUse(of: mail) == 11)
        check("input around the action is the person's", during(LocalInputTimes(keyboard: 9), period(.keyboard)).lastUse(of: mail) == 9
                && during(LocalInputTimes(keyboard: 13), period(.keyboard)).lastUse(of: mail) == 13)
        check("a running action explains its input", during(LocalInputTimes(keyboard: 50), period(.keyboard, end: nil)).lastActivity == 0)
        check("an action that hangs stops hiding input", during(LocalInputTimes(keyboard: 80), period(.keyboard, end: nil)).lastUse(of: mail) == 80)
        check("an agent action explains only its own app coming forward",
              period(nil).explainsActivation(of: mail, at: 12.3) && !period(nil).explainsActivation(of: editor, at: 12.3)
                && !period(nil).explainsActivation(of: mail, at: 13) && period(nil, any: true).explainsActivation(of: editor, at: 11)
                && !period(nil, app: nil).explainsActivation(of: nil, at: 11))
    }

    static func routes() {
        func target(_ tool: String, _ arguments: [String: Any], menu: Bool = false) -> UserActivityRoute.Target {
            UserActivityRoute.resolve(tool: tool, arguments: arguments, mutatingMenuOperation: menu).target
        }
        let named = UserActivityRoute.Target.app("Mail", pid: nil)
        for tool in ["mac_mouse", "mac_scroll", "mac_type_text", "mac_key"] {
            check("\(tool) in the background uses its app", target(tool, ["app": "Mail", "background": true]) == named)
            check("\(tool) without background uses the desktop", target(tool, ["app": "Mail"]) == .desktop)
            check("\(tool) with an invalid background uses the desktop", target(tool, ["app": "Mail", "background": 1]) == .desktop)
            check("\(tool) without an app uses the desktop", target(tool, ["background": true]) == .desktop)
        }
        for action in ["click", "double_click", "triple_click", "right_click", "middle_click", "move", "drag", "scroll", "type", "key"] {
            check("computer use \(action) defaults to the background", target("mac_computer_use", ["action": action, "app": "Mail"]) == named)
            check("computer use \(action) can be in front", target("mac_computer_use", ["action": action, "app": "Mail", "background": false]) == .desktop)
        }
        check("a background screenshot shares nothing", target("mac_computer_use", ["action": "screenshot", "app": "Mail"]) == .none)
        check("a foreground screenshot uses the desktop", target("mac_computer_use", ["action": "screenshot", "app": "Mail", "background": false]) == .desktop)
        check("an Accessibility press is background work", target("mac_ax_action", ["action": "press", "ref": "abcdef.1"]) == .ref("abcdef.1"))
        check("focus and raise are not", target("mac_ax_action", ["action": "focus", "ref": "abcdef.1"]) == .desktop
                && target("mac_ax_action", ["action": "raise", "ref": "abcdef.1"]) == .desktop)
        check("moving a window is background work", target("mac_window", ["action": "move", "window": "abcdef.1"]) == .ref("abcdef.1"))
        check("focusing and restoring a window are not", target("mac_window", ["action": "focus", "window": "abcdef.1"]) == .desktop
                && target("mac_window", ["action": "restore", "window": "abcdef.1"]) == .desktop)
        check("listing windows shares nothing", target("mac_window", ["action": "list"]) == .none)
        let parked = UserActivityRoute.resolve(tool: "mac_agent_display", arguments: ["action": "restore", "record_id": "R"], mutatingMenuOperation: false)
        check("bringing a parked window back uses its own app and needs no new look",
              parked.target == .parkedWindow("R") && !parked.requiresObservation && parked.desktopReason == nil)
        check("a restore without a record shares nothing", target("mac_agent_display", ["action": "restore"]) == .none)
        check("parking a window uses its app", target("mac_agent_display", ["action": "move", "pid": 42]) == .process(42))
        check("pressing a menu item is background work", target("mac_menu_resolve", ["app": "Mail"], menu: true) == named)
        check("browser actions use the browser", target("mac_browser_action", ["browser": "chrome"]) == .browser("chrome"))
        check("a display screenshot shares nothing", target("mac_screenshot", [:]) == .none)
        check("a named screenshot without background uses the desktop", target("mac_screenshot", ["app": "Mail"]) == .desktop)
        let paste = UserActivityRoute.resolve(tool: "mac_paste_file", arguments: ["app": "Mail", "background": true], mutatingMenuOperation: false)
        check("pasting uses the app and the clipboard", paste.target == named && paste.usesClipboard)
        let launch = UserActivityRoute.resolve(tool: "mac_launch_app", arguments: ["bundle_id": "a.b"], mutatingMenuOperation: false)
        check("covering the displays waits for the person", target("mac_curtain_enable", [:]) == .desktop)
        check("a system prompt waits for the person", target("mac_request_screen_recording", [:]) == .desktop)
        check("preparing web accessibility uses its app", target("mac_prepare_web_accessibility", ["app": "Mail"]) == named)
        check("a background launch needs no look", launch.target == .app("a.b", pid: nil) && !launch.requiresObservation)
    }

    static func observations() {
        func shown(_ tool: String, _ arguments: [String: Any] = [:], menu: Bool = false) -> AgentLook {
            AgentLook.shown(tool: tool, arguments: arguments, mutatingMenuOperation: menu)
        }
        check("lists show no app", shown("mac_window", ["action": "list"]) == .none && shown("mac_agent_display", ["action": "list"]) == .none
                && shown("mac_browser_tabs", ["browser": "chrome"]) == .none && shown("mac_dock_app_item", ["app": "Mail"]) == .none)
        check("a zoom is no new look", shown("mac_computer_use", ["action": "zoom", "app": "Mail"]) == .none)
        check("a screenshot after an action is", shown("mac_computer_use", ["action": "click", "app": "Mail"]) == .targetApp)
        check("a tree without an app shows the one in front", shown("mac_ui_tree") == .frontmostApp && shown("mac_ui_tree", ["app": "Mail"]) == .targetApp)
        check("a display screenshot identifies no app", shown("mac_screenshot") == .desktop)
        check("a menu press is no look", shown("mac_menu_resolve", ["app": "Mail"], menu: true) == .none)

        var times = AgentObservationTimes()
        times.noteLook(at: notes, time: 45)
        check("a look at one app says nothing of another", times.observedAt(.app(mail), namedApp: nil) == nil)
        check("nor of the desktop", times.observedAt(.desktop, namedApp: nil) == nil)
        check("a foreground action can rely on a look at its app", times.observedAt(.desktop, namedApp: notes) == 45)
        times.noteLookAtDesktop(time: 50)
        check("a look at the desktop identifies no app", times.observedAt(.app(mail), namedApp: nil) == nil && times.observedAt(.desktop, namedApp: nil) == 50)
        check("a look just after use may show the app before it", UserActivityGate.isOutdated(seenAt: 10.4, lastUse: 10)
                && !UserActivityGate.isOutdated(seenAt: 10.6, lastUse: 10))
        let record = UserActivityRecord(writer: app, startedAt: 100, frontmost: nil)
        check("a record nobody refreshes expires", !record.isStale(at: 114) && record.isStale(at: 116) && record.isStale(at: 10))
    }

    /// Steps through a session the way MacControl.app and two Helpers share it.
    static func scenarios() {
        var record = UserActivityRecord(writer: app, startedAt: 0, frontmost: editor)
        var first = AgentObservationTimes(), second = AgentObservationTimes()
        var worked = 0
        // The person types in the editor for a minute; an agent works in Mail the whole time.
        for second in stride(from: 10.0, through: 70, by: 1) {
            record.noteInput(LocalInputTimes(keyboard: second), keyboardApps: [editor, editor], clickApps: [])
            first.noteLook(at: mail, time: second + 0.1)
            if decide(record, .app(mail), seen: first.observedAt(.app(mail), namedApp: nil), now: second + 0.2) == .allow { worked += 1 }
        }
        check("an agent works through a minute of typing elsewhere", worked == 61)
        // The person moves to Mail. The first agent gives way; the second goes on in Notes.
        second.noteLook(at: notes, time: 70)
        record.noteUse(of: [mail], at: 80); record.frontmost = mail
        check("the agent gives way in the app the person moved to", decide(record, .app(mail), seen: first.observedAt(.app(mail), namedApp: nil), now: 80.3) == .wait(seconds: 30))
        check("the other agent is not stopped", decide(record, .app(notes), seen: second.observedAt(.app(notes), namedApp: nil), now: 80.3) == .allow)
        // The person returns to the editor and keeps typing there.
        record.noteUse(of: [mail, editor], at: 100); record.frontmost = editor
        record.noteInput(LocalInputTimes(keyboard: 106), keyboardApps: [editor, editor], clickApps: [])
        check("the old view is still refused", decide(record, .app(mail), seen: first.observedAt(.app(mail), namedApp: nil), now: 106) == .observeAgain)
        first.noteLook(at: mail, time: 106.5)
        check("the agent goes on by itself after a new look", decide(record, .app(mail), seen: first.observedAt(.app(mail), namedApp: nil), now: 107) == .allow)
        check("foreground work still waits", decide(record, .desktop, seen: 106.5, now: 107) == .wait(seconds: 29))
    }

    static func storage() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("user-activity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        check("no record without the app", try UserActivityStore.read(at: base) == nil)
        guard let me = ActivityProcess.current else { return check("this process is identified", false) }
        check("this process is running", me.isRunning && !ActivityProcess(pid: me.pid, startSeconds: 1, startMicroseconds: 0).isRunning)
        var record = UserActivityRecord(writer: me, startedAt: 1, frontmost: editor)
        record.noteUse(of: Set((0..<Int32(UserActivityRecord.maximumApps)).map { ActivityProcess(pid: 99_999 - $0, startSeconds: 1_999_999_999, startMicroseconds: 999_999) }), at: 123_456_789.123456)
        try UserActivityStore.write(record, at: base)
        check("the largest record is read back", try UserActivityStore.read(at: base) == record)
        check("a record whose app has quit is not used", try UserActivityStore.read(at: base, isRunning: { _ in false }) == nil)
        let directory = try CurtainIPCStore.directoryURL(baseDirectory: base, create: false)!
        try CurtainPrivateFile.writeAtomically(Data("{".utf8), to: directory.appendingPathComponent("user-activity"))
        check("a corrupt record is an error", (try? UserActivityStore.read(at: base)) == nil && { do { _ = try UserActivityStore.read(at: base); return false } catch { return true } }())

        let period = AgentInputPeriod(start: 123_456_789.123456, end: 123_456_789.123456, process: me, input: .keyboard, canActivateAnyApp: true)
        let presence = HelperActivityPresence(version: 1, process: me, periods: Array(repeating: period, count: HelperActivityPresence.maximumPeriods))
        check("a Helper without presence is not seen as current", UserActivityStore.presence(of: me, at: base) == nil)
        try UserActivityStore.writePresence(presence, at: base)
        check("the largest presence is read back", UserActivityStore.presence(of: me, at: base) == presence)
        check("running presences are found", UserActivityStore.runningPresences(at: base) == [presence])
        check("presence of an earlier process with the PID does not count",
              UserActivityStore.presence(of: ActivityProcess(pid: me.pid, startSeconds: 1, startMicroseconds: 0), at: base) == nil)
        UserActivityStore.removeAbandonedPresence(at: base)
        check("a running Helper's presence stays", UserActivityStore.presence(of: me, at: base) == presence)
        UserActivityStore.removePresence(of: me, at: base)
        check("presence is removed at exit", UserActivityStore.presence(of: me, at: base) == nil)
    }

    static func log() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("agent-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("agent-activity.log")
        func entry(_ event: AgentActivityEntry.Event, _ kind: AgentActivityEntry.Kind, _ mode: AgentActivityEntry.Mode, app: String?, tool: String = "mac_ax_action", at time: TimeInterval) -> AgentActivityEntry {
            AgentActivityEntry(time: Date(timeIntervalSince1970: time), id: UUID(), event: event, kind: kind, mode: mode, tool: tool,
                               action: "press", bundleID: app, appName: app, appPID: 1, client: "Agent", helperPID: 2,
                               desktopReason: nil, error: nil, waitSeconds: nil)
        }
        let entries = [entry(.started, .operate, .background, app: "a", at: 1), entry(.done, .operate, .background, app: "a", at: 2),
                       entry(.gaveWay, .operate, .background, app: "b", at: 3), entry(.started, .read, .background, app: "a", at: 4),
                       entry(.started, .operate, .desktop, app: nil, at: 5)]
        for item in entries { try AgentActivityLog.append(item, to: url) }
        check("every line is read back in order", try AgentActivityLog.read(from: url).entries == entries)
        var info = stat()
        check("only the user can read the log", stat(url.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        let summaries = AgentAppUseSummary.summaries(entries)
        check("a refused action does not count as use", summaries.map(\.id) == ["", "a"])
        check("background actions and reads are counted apart", summaries.last?.backgroundActions == 1 && summaries.last?.reads == 1 && summaries.last?.desktopActions == 0)
        let asked = AgentAppUseSummary.summaries(entries + [
            entry(.started, .operate, .background, app: nil, tool: "mac_request_control_return", at: 6),
            entry(.started, .operate, .background, app: "mac_request_control_return", at: 7)])
        check("a request to return control is listed apart from the whole desktop and from an app with its name",
              asked.map(\.id) == ["mac_request_control_return", AgentAppUseSummary.controlReturnID, "", "a"]
                && asked[2].backgroundActions == 0 && asked[2].desktopActions == 1)

        let handle = try FileHandle(forWritingTo: url); try handle.seekToEnd(); try handle.write(contentsOf: Data("broken\n".utf8)); try handle.close()
        check("a damaged line is reported", try AgentActivityLog.read(from: url).unreadableLines == 1)

        // Several writers fill small files at once: no line may be lost or mixed while files are replaced.
        let busy = base.appendingPathComponent("busy.log")
        DispatchQueue.concurrentPerform(iterations: 60) { index in
            try? AgentActivityLog.append(entry(.started, .operate, .background, app: "app\(index)", at: TimeInterval(index)), to: busy, maximumBytes: 6_000)
        }
        let reading = try AgentActivityLog.read(from: busy)
        check("concurrent writers lose no line", Set(reading.entries.compactMap(\.bundleID)).count == 60 && reading.entries.count == 60 && reading.unreadableLines == 0)
        check("a full file is kept as an archive", FileManager.default.fileExists(atPath: busy.path + ".1"))

        let blocked = base.appendingPathComponent("blocked.log")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        check("an unwritable log is an error", (try? AgentActivityLog.append(entries[0], to: blocked)) == nil)
    }
}
