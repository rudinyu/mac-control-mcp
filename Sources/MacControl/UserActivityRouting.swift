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
        /// A window MacControl moved, by its restore record.
        case parkedWindow(String)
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
    /// The real device a foreground action uses.
    var realInput: AgentInputPeriod.Input?

    static let none = UserActivityRoute(target: .none)

    static func resolve(tool: String, arguments: [String: Any], mutatingMenuOperation: Bool) -> UserActivityRoute {
        func desktop(_ reason: String, requiresObservation: Bool = true,
                     input: AgentInputPeriod.Input? = nil) -> UserActivityRoute {
            UserActivityRoute(target: .desktop, requiresObservation: requiresObservation,
                              desktopReason: reason, canActivateApps: true, realInput: input)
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
            return background == true ? app() : desktop("background_not_requested",
                                                        input: ["mac_type_text", "mac_key"].contains(tool) ? .keyboard : .pointer)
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
            guard runsInBackground else {
                return desktop("background_not_requested", input: ["type", "key"].contains(action) ? .keyboard : .pointer)
            }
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
            case "restore":
                // Sets one window's position through Accessibility, like mac_window. The restore checks the exact
                // process, window, and place against its record, so it needs no new look.
                return text(arguments["record_id"]).map {
                    UserActivityRoute(target: .parkedWindow($0), requiresObservation: false)
                } ?? .none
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
        case "mac_curtain_enable":
            return desktop("covers_displays", requiresObservation: false)
        case "mac_request_screen_recording":
            return desktop("shows_system_prompt", requiresObservation: false)
        case "mac_prepare_web_accessibility":
            var route = app()
            route.requiresObservation = false
            return route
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

/// What a finished call showed the agent. Only pixels, an element tree, or page contents count as looking at an app;
/// lists of windows, menus, or records do not, and neither does a zoom into an earlier image.
enum AgentLook: Equatable {
    case none
    /// The app the call names or its reference belongs to.
    case targetApp
    case frontmostApp
    case browser
    /// Whatever the displays showed, which identifies no single app.
    case desktop

    static func shown(tool: String, arguments: [String: Any], mutatingMenuOperation: Bool) -> AgentLook {
        let namesTarget = arguments["app"] != nil || arguments["root"] != nil || arguments["owner_window_ref"] != nil
        switch tool {
        case "mac_ui_tree", "mac_find": return namesTarget ? .targetApp : .frontmostApp
        case "mac_dialog_inspect": return .targetApp
        case "mac_screenshot", "mac_screenshot_markup": return namesTarget ? .targetApp : .desktop
        case "mac_menu_resolve": return mutatingMenuOperation ? .none : .targetApp
        case "mac_computer_use": return arguments["action"] as? String == "zoom" ? .none : .targetApp
        case "mac_browser_snapshot": return .browser
        default: return .none
        }
    }
}

/// When this Helper last looked at each app, for actions that carry no screenshot or reference of their own.
struct AgentObservationTimes {
    private var apps: [ActivityProcess: TimeInterval] = [:]
    private var desktop: TimeInterval?

    mutating func noteLook(at process: ActivityProcess, time: TimeInterval) { apps[process] = max(time, apps[process] ?? time) }
    mutating func noteLookAtDesktop(time: TimeInterval) { desktop = max(time, desktop ?? time) }

    /// For the desktop, a look at the app the action names counts too.
    func observedAt(_ scope: UserActivityScope, namedApp: ActivityProcess?) -> TimeInterval? {
        switch scope {
        case .none: nil
        case .app(let process): apps[process]
        case .desktop: [desktop, namedApp.flatMap { apps[$0] }].compactMap { $0 }.max()
        }
    }
}
