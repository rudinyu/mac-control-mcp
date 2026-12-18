import Foundation

enum RuntimeAppVersion {
    static func resolve(runningBundleIdentifier: String?, bundleURL: URL?) -> String? {
        guard let runningBundleIdentifier,
              !runningBundleIdentifier.isEmpty,
              let bundleURL,
              let bundle = Bundle(url: bundleURL) else {
            return nil
        }

        return resolve(
            runningBundleIdentifier: runningBundleIdentifier,
            bundleIdentifier: bundle.bundleIdentifier,
            infoDictionary: bundle.infoDictionary)
    }

    static func resolve(
        runningBundleIdentifier: String?,
        bundleIdentifier: String?,
        infoDictionary: [String: Any]?) -> String? {
        guard let runningBundleIdentifier,
              !runningBundleIdentifier.isEmpty,
              let bundleIdentifier,
              bundleIdentifier == runningBundleIdentifier,
              let version = infoDictionary?["CFBundleShortVersionString"] as? String else {
            return nil
        }

        let versionBytes = version.utf8
        guard !version.isEmpty,
              versionBytes.prefix(129).count <= 128,
              version == version.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return version
    }
}
