import CoreFoundation
import Foundation

/// Which part of the Mac a tool call would share with the person using it. Everything that can run without taking the
/// front, the pointer, or the keyboard counts as background work on one app; only the rest waits for an idle Mac.
struct UserActivityRoute: Equatable {
    enum Target: Equatable {
        case none
        case app(String, pid: Int32?)
        case process(Int32)
        case ref(String)
        case browser(String)
        case desktop
    }

    let target: Target
    /// Input was chosen from something the agent saw, so it must have looked since the person last used the target.
    var requiresObservation = true
    /// The action borrows the clipboard, which the person shares in every app.
    var usesClipboard = false
    /// Why the action cannot run in the background, for the log.
    var desktopReason: String?
    /// The action can bring an app to the front.
    var canActivateApps = false

    static let none = UserActivityRoute(target: .none)

    static func resolve(tool: String, arguments: [String: Any], mutatingMenuOperation: Bool) -> UserActivityRoute {
        func desktop(_ reason: String, requiresObservation: Bool = true) -> UserActivityRoute {
            UserActivityRoute(target: .desktop, requiresObservation: requiresObservation,
                              desktopReason: reason, canActivateApps: true)
        }
        func app(_ pid: Int32? = nil) -> UserActivityRoute {
            guard let name = text(arguments["app"]) else { return desktop("no_app_named") }
            return UserActivityRoute(target: .app(name, pid: pid))
        }
        func reference(_ key: String) -> UserActivityRoute {
            // Without a ref the call fails on its own arguments.
            text(arguments[key]).map { UserActivityRoute(target: .ref($0)) } ?? .none
        }
        let background = boolean(arguments["background"])
        let action = arguments["action"] as? String ?? ""
        switch tool {
        case "mac_mouse", "mac_scroll", "mac_type_text", "mac_key":
            return background == true ? app() : desktop("background_not_requested")
        case "mac_paste_file", "mac_paste_clipboard":
            guard background == true else { return desktop("background_not_requested") }
            var route = app()
            route.usesClipboard = true
            return route
        case "mac_computer_use":
            let runsInBackground = arguments["background"] == nil || background == true
            if action == "screenshot" {
                return runsInBackground ? .none : desktop("background_not_requested", requiresObservation: false)
            }
            guard ["click", "double_click", "triple_click", "right_click", "middle_click",
                   "move", "drag", "scroll", "type", "key"].contains(action) else { return .none }
            guard runsInBackground else { return desktop("background_not_requested") }
            return app((arguments["pid"] as? NSNumber).flatMap { Int32(exactly: $0) })
        case "mac_ax_action":
            // An Accessibility action never activates its app, except for these two.
            return ["focus", "raise"].contains(action) ? desktop("brings_app_to_front") : reference("ref")
        case "mac_ax_select_text":
            return reference("ref")
        case "mac_menu_resolve":
            return mutatingMenuOperation ? app() : .none
        case "mac_window":
            switch action {
            case "list": return .none
            case "move", "resize", "minimize": return reference("window")
            default: return desktop("brings_app_to_front")
            }
        case "mac_agent_display":
            switch action {
            case "move":
                return (arguments["pid"] as? NSNumber).flatMap { Int32(exactly: $0) }
                    .map { UserActivityRoute(target: .process($0)) } ?? .none
            case "restore": return desktop("window_not_identified")
            default: return .none
            }
        case "mac_browser_action", "mac_browser_navigate", "mac_browser_download":
            return text(arguments["browser"]).map { UserActivityRoute(target: .browser($0)) } ?? .none
        case "mac_screenshot", "mac_screenshot_markup":
            // Naming an app without background brings that app to the front; a display capture changes nothing.
            return arguments["app"] != nil && background != true
                ? desktop("background_not_requested", requiresObservation: false) : .none
        case "mac_launch_app":
            guard arguments["background"] == nil || background == true else {
                return desktop("background_not_requested", requiresObservation: false)
            }
            return text(arguments["bundle_id"]).map {
                UserActivityRoute(target: .app($0, pid: nil), requiresObservation: false, canActivateApps: true)
            } ?? .none
        default:
            return .none
        }
    }

    private static func text(_ value: Any?) -> String? {
        guard let value = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

/// When this Helper last looked at each app, compared with when the person last used it.
struct AgentObservationTimes {
    private var apps: [ActivityProcess: TimeInterval] = [:]
    private var everyApp: TimeInterval?
    private var latest: TimeInterval?
    private var unknownUntil: TimeInterval?

    mutating func noteLook(at process: ActivityProcess, time: TimeInterval) {
        apps[process] = max(time, apps[process] ?? time)
        latest = max(time, latest ?? time)
    }

    mutating func noteLookAtEveryApp(time: TimeInterval) {
        everyApp = max(time, everyApp ?? time)
        latest = max(time, latest ?? time)
    }

    /// A look whose app is not known proves only that the agent has seen the desktop.
    mutating func noteUnidentifiedLook(time: TimeInterval) { latest = max(time, latest ?? time) }

    func observedAt(_ scope: UserActivityScope) -> TimeInterval? {
        switch scope {
        case .none: nil
        case .desktop: latest
        case .app(let process): [apps[process], everyApp].compactMap { $0 }.max()
        }
    }

    enum Outdated: Equatable {
        case processes([ActivityProcess])
        case everything
    }

    /// What this Helper saw before the person's last use, whose screenshots and references must go.
    mutating func outdated(by record: UserActivityRecord) -> Outdated {
        defer { unknownUntil = record.unknownUntil }
        if unknownUntil != record.unknownUntil, let latest, latest <= record.unknownUntil { return .everything }
        return .processes(record.apps.map(\.process).filter { process in
            let scope = UserActivityScope.app(process)
            return observedAt(scope) != nil
                && UserActivityGate.observationIsStale(record, scope: scope, observedAt: observedAt(scope))
        })
    }
}
