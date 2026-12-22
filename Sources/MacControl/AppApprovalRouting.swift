import Foundation

/// What a call needs the person's approval for. Tools check the result again with the exact process they act on, so
/// a route that names too little is refused there and never allowed by mistake.
enum AppApprovalRoute: Equatable {
    /// Reports only MacControl's own state, or protects the person.
    case none
    /// The apps that the call's app, references, and screenshot identify.
    case named
    case frontmostApp
    case bundle(String)
    case browser(String)
    case screen

    static let referenceKeys = ["ref", "root", "owner_window_ref", "window_ref", "window", "field"]

    static func resolve(tool: String, arguments: [String: Any]) -> AppApprovalRoute {
        let namesApp = arguments["app"] != nil
        let namesTarget = namesApp || arguments["screenshot_id"] != nil || referenceKeys.contains { arguments[$0] != nil }
        switch tool {
        case "mac_status", "mac_diagnostics", "mac_list_apps", "mac_curtain_status", "mac_curtain_enable", "mac_request_control_return",
             "mac_request_screen_recording", "mac_record_status", "mac_record_stop":
            return .none
        case "mac_launch_app":
            return (arguments["bundle_id"] as? String).map { .bundle($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? .none
        case "mac_agent_display":
            // Listing and restoring concern only windows that MacControl itself moved.
            guard arguments["action"] as? String == "move" else { return .none }
            return (arguments["bundle_id"] as? String).map { .bundle($0) } ?? .none
        case "mac_browser_tabs", "mac_browser_snapshot", "mac_browser_action", "mac_browser_navigate",
             "mac_browser_download", "mac_browser_download_status":
            return (arguments["browser"] as? String).map { .browser($0) } ?? .none
        case "mac_record_start":
            return .screen
        case "mac_screenshot", "mac_screenshot_markup":
            // Without background the image is of a whole display, whichever app is named.
            return namesApp && arguments["background"] as? Bool == true ? .named : .screen
        case "mac_window" where arguments["action"] as? String == "list":
            return namesApp ? .named : .screen
        case "mac_mouse":
            // Foreground coordinates come from a display image, which needs the screen even with an app.
            return namesApp && arguments["background"] as? Bool == true ? .named : .screen
        case "mac_scroll":
            return namesApp ? .named : .screen
        default:
            return namesTarget ? .named : .frontmostApp
        }
    }
}
