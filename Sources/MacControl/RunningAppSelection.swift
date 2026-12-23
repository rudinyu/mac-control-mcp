import Foundation

/// Which running apps a name or bundle ID means. More than one is reported as ambiguous and never chosen from.
enum RunningAppSelection {
    static func matches<App>(_ query: String, in apps: [App], bundleID: (App) -> String?, name: (App) -> String?) -> [App] {
        func isQuery(_ value: String?) -> Bool { value?.caseInsensitiveCompare(query) == .orderedSame }
        let byBundle = apps.filter { isQuery(bundleID($0)) }
        return byBundle.isEmpty ? apps.filter { isQuery(name($0)) } : byBundle
    }
}
