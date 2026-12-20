import Foundation

enum PrivacyPane {
    static let helperBundleID = "tw.com.eaman.MacControl.control"
}

@main
private struct InstallerHelperRefreshTests {
    static func main() throws {
        try testFreshInstall()
        try testSameVersionIsNoOp()
        try testNewerVersionReplacesInstalledHelper()
        try testInvalidBundledSourcesPreserveInstalledHelper()
        print("Installer helper refresh tests passed")
    }

    private static func testFreshInstall() throws {
        try withPrivateFixtureRoot { root in
            let source = root.appendingPathComponent("Bundle/MacControlHelper.app")
            let destination = root.appendingPathComponent("Support/MacControlHelper.app")
            try makeBundle(at: source, version: "1", executableContents: "fresh helper")

            let wasFreshInstall = try Installer.installControlHelper(source: source, destination: destination)

            precondition(wasFreshInstall, "a first install should report that no prior helper existed")
            try assertInstalledHelper(at: destination, version: "1", executableContents: "fresh helper")
            try assertOnlyInstalledHelperRemains(in: destination.deletingLastPathComponent())
        }
    }

    private static func testSameVersionIsNoOp() throws {
        try withPrivateFixtureRoot { root in
            let source = root.appendingPathComponent("Bundle/MacControlHelper.app")
            let destination = root.appendingPathComponent("Support/MacControlHelper.app")
            try makeBundle(at: source, version: "2", executableContents: "bundled copy")
            try makeBundle(at: destination, version: "2", executableContents: "installed copy")

            let wasFreshInstall = try Installer.installControlHelper(source: source, destination: destination)

            precondition(!wasFreshInstall, "a same-version helper should not report a first install")
            try assertInstalledHelper(at: destination, version: "2", executableContents: "installed copy")
            try assertOnlyInstalledHelperRemains(in: destination.deletingLastPathComponent())
        }
    }

    private static func testNewerVersionReplacesInstalledHelper() throws {
        try withPrivateFixtureRoot { root in
            let source = root.appendingPathComponent("Bundle/MacControlHelper.app")
            let destination = root.appendingPathComponent("Support/MacControlHelper.app")
            try makeBundle(at: source, version: "3", executableContents: "new helper")
            try makeBundle(at: destination, version: "2", executableContents: "old helper")

            let wasFreshInstall = try Installer.installControlHelper(source: source, destination: destination)

            precondition(!wasFreshInstall, "replacing an existing helper should not report a first install")
            try assertInstalledHelper(at: destination, version: "3", executableContents: "new helper")

            let sourceServer = source.appendingPathComponent("Contents/MacOS/mac-control-mcp")
            try Data("same-version bundled copy".utf8).write(to: sourceServer)
            let wasRepeatedInstall = try Installer.installControlHelper(source: source, destination: destination)

            precondition(!wasRepeatedInstall, "a repeated same-version install should remain a no-op")
            try assertInstalledHelper(at: destination, version: "3", executableContents: "new helper")
            try assertOnlyInstalledHelperRemains(in: destination.deletingLastPathComponent())
        }
    }

    private static func testInvalidBundledSourcesPreserveInstalledHelper() throws {
        try withPrivateFixtureRoot { root in
            let destination = root.appendingPathComponent("Support/MacControlHelper.app")
            try makeBundle(at: destination, version: "4", executableContents: "keep installed helper")

            let malformed = root.appendingPathComponent("Malformed/MacControlHelper.app")
            try makeBundle(at: malformed, version: "5", executableContents: "invalid helper", malformedInfo: true)
            try assertInstallFailsWithoutChangingDestination(source: malformed, destination: destination)

            let wrongIdentity = root.appendingPathComponent("WrongIdentity/MacControlHelper.app")
            try makeBundle(at: wrongIdentity, version: "5", executableContents: "invalid helper",
                           bundleIdentifier: "tw.com.eaman.MacControl.other")
            try assertInstallFailsWithoutChangingDestination(source: wrongIdentity, destination: destination)

            let missingExecutable = root.appendingPathComponent("MissingExecutable/MacControlHelper.app")
            try makeBundle(at: missingExecutable, version: "5", executableContents: nil)
            try assertInstallFailsWithoutChangingDestination(source: missingExecutable, destination: destination)
            try assertOnlyInstalledHelperRemains(in: destination.deletingLastPathComponent())
        }
    }

    private static func assertInstallFailsWithoutChangingDestination(source: URL, destination: URL) throws {
        do {
            _ = try Installer.installControlHelper(source: source, destination: destination)
            preconditionFailure("an invalid bundled helper should fail validation")
        } catch is InstallFailure {
            // Expected: all source validation happens before the installed helper is moved.
        }
        try assertInstalledHelper(at: destination, version: "4", executableContents: "keep installed helper")
    }

    private static func assertInstalledHelper(at bundle: URL,
                                              version: String,
                                              executableContents: String) throws {
        let infoURL = bundle.appendingPathComponent("Contents/Info.plist")
        let infoData = try Data(contentsOf: infoURL)
        guard let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any] else {
            preconditionFailure("expected a readable helper Info.plist at \(infoURL.path)")
        }
        precondition(info["CFBundleIdentifier"] as? String == PrivacyPane.helperBundleID)
        let installedVersion = info["CFBundleVersion"] as? String
        precondition(installedVersion == version,
                     "expected helper version \(version), got \(installedVersion ?? "<missing>") at \(bundle.path)")

        let executable = bundle.appendingPathComponent("Contents/MacOS/mac-control-mcp")
        precondition(FileManager.default.isExecutableFile(atPath: executable.path))
        let contents = try String(contentsOf: executable, encoding: .utf8)
        precondition(contents == executableContents)
    }

    private static func assertOnlyInstalledHelperRemains(in support: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: support.path).sorted()
        precondition(names == ["MacControlHelper.app"], "staging or rollback bundles should be removed: \(names)")
    }

    private static func makeBundle(at bundle: URL,
                                   version: String,
                                   executableContents: String?,
                                   bundleIdentifier: String = PrivacyPane.helperBundleID,
                                   malformedInfo: Bool = false) throws {
        let fileManager = FileManager.default
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try fileManager.createDirectory(at: macOS, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])

        let infoURL = contents.appendingPathComponent("Info.plist")
        if malformedInfo {
            try Data("not a property list".utf8).write(to: infoURL)
        } else {
            let info: [String: Any] = [
                "CFBundleExecutable": "mac-control-mcp",
                "CFBundleIdentifier": bundleIdentifier,
                "CFBundleName": "MacControlHelper",
                "CFBundlePackageType": "APPL",
                "CFBundleVersion": version,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: infoURL)
        }

        if let executableContents {
            let executable = macOS.appendingPathComponent("mac-control-mcp")
            try Data(executableContents.utf8).write(to: executable)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
    }

    private static func withPrivateFixtureRoot(_ operation: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacControlHelperInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try operation(root)
    }
}

// Minimal compile-time dependencies let this test build the production Installer.swift in isolation.
enum CPU {
    case appleSilicon
    case intel
}

struct Download {
    let name: String
    let url: URL
    let sha256: String
}

enum Manifest {
    static let limaVersion = "test"
    static let colimaVersion = "test"
    static let dockerVersion = "test"
    static let appleContainerTeamID = "TESTTEAM"
    static let appleContainer = Download(name: "container", url: URL(fileURLWithPath: "/tmp/container.pkg"), sha256: "")

    static func lima(_ cpu: CPU) -> Download { appleContainer }
    static func colima(_ cpu: CPU) -> Download { appleContainer }
    static func dockerCLI(_ cpu: CPU) -> Download { appleContainer }
}

struct RunResult {
    let exitCode: Int
    let stdout: String
    let stderr: String
    let timedOut: Bool
}

enum Checksum {
    static func matches(_ url: URL, _ sha256: String) -> Bool { false }
}

func runProcess(_ program: String,
                _ arguments: [String],
                environment: [String: String]?,
                timeout: TimeInterval,
                outputLimit: Int) throws -> RunResult {
    RunResult(exitCode: 1, stdout: "", stderr: "", timedOut: false)
}

func resolvedPath(_ url: URL) -> String { url.standardizedFileURL.path }

enum RuntimeChoice {
    case appleContainer
    case existingDocker(String)
    case managedColima
}

enum ContainerKind {
    case apple
    case docker
}

struct SandboxRun {
    init(name: String, image: String, workspace: String, readOnly: [URL], workdir: String, command: String) {}
}

struct ContainerRuntime {
    let kind: ContainerKind
    let program: String
    let environment: [String: String]

    func imageExistsArguments(_ image: String) -> [String] { [] }
    func buildArguments(image: String, context: String) -> [String] { [] }
    func runArguments(_ run: SandboxRun) throws -> [String] { [] }
}
