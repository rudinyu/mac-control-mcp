import Foundation

@main
private struct RuntimeAppVersionTests {
    private static var failures: [String] = []
    private static let bundleIdentifier = "test.synthetic.runtime-version"

    static func main() throws {
        try testReadsMatchingSyntheticBundleVersion()
        try testRejectsBundleIdentifierMismatch()
        testRejectsUnavailableBundleMetadata()
        try testRejectsMissingAndWrongTypeVersionMetadata()
        testRejectsInvalidVersionStrings()
        testEnforcesUTF8ByteLimit()

        guard failures.isEmpty else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
        print("Runtime app version tests passed")
    }

    private static func testReadsMatchingSyntheticBundleVersion() throws {
        try withSyntheticBundle(version: "26.6.0") { bundleURL in
            check("matching bundle identifier returns the bundle short version",
                  RuntimeAppVersion.resolve(runningBundleIdentifier: bundleIdentifier, bundleURL: bundleURL) == "26.6.0")
        }
    }

    private static func testRejectsBundleIdentifierMismatch() throws {
        try withSyntheticBundle(identifier: "test.synthetic.other", version: "26.6.0") { bundleURL in
            check("bundle identifier mismatch fails closed",
                  RuntimeAppVersion.resolve(runningBundleIdentifier: bundleIdentifier, bundleURL: bundleURL) == nil)
        }
    }

    private static func testRejectsUnavailableBundleMetadata() {
        check("missing bundle URL fails closed",
              RuntimeAppVersion.resolve(runningBundleIdentifier: bundleIdentifier, bundleURL: nil) == nil)
        check("bundle URL without readable metadata fails closed",
              RuntimeAppVersion.resolve(
                runningBundleIdentifier: bundleIdentifier,
                bundleURL: URL(fileURLWithPath: "/missing.app")) == nil)
        check("missing running bundle identifier fails closed",
              RuntimeAppVersion.resolve(runningBundleIdentifier: nil, bundleURL: URL(fileURLWithPath: "/missing.app")) == nil)
        check("empty running bundle identifier fails closed",
              RuntimeAppVersion.resolve(runningBundleIdentifier: "", bundleURL: URL(fileURLWithPath: "/missing.app")) == nil)
    }

    private static func testRejectsMissingAndWrongTypeVersionMetadata() throws {
        try withSyntheticBundle(version: nil) { bundleURL in
            check("missing CFBundleShortVersionString fails closed",
                  RuntimeAppVersion.resolve(runningBundleIdentifier: bundleIdentifier, bundleURL: bundleURL) == nil)
        }
        try withSyntheticBundle(versionValue: 26) { bundleURL in
            check("non-string CFBundleShortVersionString fails closed",
                  RuntimeAppVersion.resolve(runningBundleIdentifier: bundleIdentifier, bundleURL: bundleURL) == nil)
        }
        check("unavailable info dictionary fails closed",
              RuntimeAppVersion.resolve(
                runningBundleIdentifier: bundleIdentifier,
                bundleIdentifier: bundleIdentifier,
                infoDictionary: nil) == nil)
    }

    private static func testRejectsInvalidVersionStrings() {
        for (name, version) in [
            ("empty", ""),
            ("leading whitespace", " 1.0"),
            ("trailing newline", "1.0\n"),
            ("embedded control character", "1.0\u{0007}beta"),
        ] {
            check("\(name) version fails closed",
                  RuntimeAppVersion.resolve(
                    runningBundleIdentifier: bundleIdentifier,
                    bundleIdentifier: bundleIdentifier,
                    infoDictionary: ["CFBundleShortVersionString": version]) == nil)
        }
    }

    private static func testEnforcesUTF8ByteLimit() {
        let exactly128Bytes = String(repeating: "é", count: 64)
        let over128Bytes = String(repeating: "é", count: 65)
        check("version of exactly 128 UTF-8 bytes is accepted",
              RuntimeAppVersion.resolve(
                runningBundleIdentifier: bundleIdentifier,
                bundleIdentifier: bundleIdentifier,
                infoDictionary: ["CFBundleShortVersionString": exactly128Bytes]) == exactly128Bytes)
        check("version over 128 UTF-8 bytes is rejected",
              RuntimeAppVersion.resolve(
                runningBundleIdentifier: bundleIdentifier,
                bundleIdentifier: bundleIdentifier,
                infoDictionary: ["CFBundleShortVersionString": over128Bytes]) == nil)
    }

    private static func withSyntheticBundle(
        identifier: String = bundleIdentifier,
        version: String? = "1.0",
        versionValue: Any? = nil,
        _ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("runtime-app-version-\(UUID().uuidString)", isDirectory: true)
        let bundleURL = root.appendingPathComponent("Synthetic.app", isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var info: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundlePackageType": "APPL",
        ]
        if let versionValue {
            info["CFBundleShortVersionString"] = versionValue
        } else if let version {
            info["CFBundleShortVersionString"] = version
        }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
        try body(bundleURL)
    }

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
}
