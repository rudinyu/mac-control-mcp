import Foundation

// Where MacControl keeps what it installs. Nothing here needs administrator rights.
struct AppPaths {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let bundle = Bundle.main.bundleURL

    var support: URL { home.appendingPathComponent("Library/Application Support/MacControl") }
    var runtime: URL { support.appendingPathComponent("runtime") }
    var runtimeBin: URL { runtime.appendingPathComponent("bin") }
    var lima: URL { runtime.appendingPathComponent("lima-\(Manifest.limaVersion)") }
    var colima: URL { runtimeBin.appendingPathComponent("colima") }
    var docker: URL { runtimeBin.appendingPathComponent("docker") }
    // Colima's docker commands write contexts here, so the user's own Docker settings are never changed.
    var dockerConfig: URL { support.appendingPathComponent("docker-config") }
    var downloads: URL { support.appendingPathComponent("downloads") }
    // Colima keeps profiles in ~/.colima; a short path keeps Lima's sockets under the macOS length limit.
    // MacControl runs Colima without COLIMA_HOME, so its profile lives in Colima's default ~/.colima.
    var colimaProfileFolder: URL { home.appendingPathComponent(".colima/\(Installer.colimaProfile)") }
    var colimaSocket: URL { colimaProfileFolder.appendingPathComponent("docker.sock") }
    var marker: URL { runtime.appendingPathComponent("installed-versions") }

    var helpers: URL { bundle.appendingPathComponent("Contents/Helpers") }
    // The signed helper is bundled as an install source, then copied outside MacControl.app so it gets its own TCC identity.
    var bundledControlHelperApp: URL { helpers.appendingPathComponent("MacControlHelper.app") }
    var bundledControlServer: URL { bundledControlHelperApp.appendingPathComponent("Contents/MacOS/mac-control-mcp") }
    var controlHelperApp: URL { support.appendingPathComponent("MacControlHelper.app") }
    var controlServer: URL { controlHelperApp.appendingPathComponent("Contents/MacOS/mac-control-mcp") }
    var execServer: URL { helpers.appendingPathComponent("mac-exec-mcp") }
    var sandboxContext: URL { bundle.appendingPathComponent("Contents/Resources/sandbox") }
    var appleContainer: URL { URL(fileURLWithPath: "/usr/local/bin/container") }
}

struct InstallFailure: Error, CustomStringConvertible {
    let description: String
}

enum Installer {
    static let colimaProfile = "maccontrol"
    static let image = "mac-exec-sandbox:latest"
    static let paths = AppPaths()

    static var installedVersions: String {
        "colima \(Manifest.colimaVersion), lima \(Manifest.limaVersion), docker \(Manifest.dockerVersion)"
    }

    // Install the already-signed helper outside MacControl.app. Keep its bundle ID and signature intact so
    // Launch Services and TCC treat it as the same Developer ID app at its new, independent location.
    @discardableResult
    static func installControlHelper() throws -> Bool {
        try installControlHelper(source: paths.bundledControlHelperApp, destination: paths.controlHelperApp)
    }

    // The path-taking entry point keeps the production installer testable with private synthetic bundles.
    @discardableResult
    static func installControlHelper(source: URL, destination: URL) throws -> Bool {
        let fm = FileManager.default
        let sourceServer = source.appendingPathComponent("Contents/MacOS/mac-control-mcp")
        let support = destination.deletingLastPathComponent()
        guard let sourceBundle = Bundle(url: source),
              sourceBundle.bundleIdentifier == PrivacyPane.helperBundleID,
              let version = sourceBundle.infoDictionary?["CFBundleVersion"] as? String,
              fm.isExecutableFile(atPath: sourceServer.path) else {
            throw InstallFailure(description: String(localized: "MacControlHelper.app is missing or invalid in MacControl.app. Reinstall MacControl and try again."))
        }

        let installedInfo = bundleInfoDictionary(at: destination)
        if installedInfo?["CFBundleIdentifier"] as? String == PrivacyPane.helperBundleID,
           installedInfo?["CFBundleVersion"] as? String == version,
           fm.isExecutableFile(atPath: destination.appendingPathComponent("Contents/MacOS/mac-control-mcp").path) {
            return false
        }

        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        let staging = support.appendingPathComponent("MacControlHelper-\(UUID().uuidString).app")
        let previous = support.appendingPathComponent("MacControlHelper-previous-\(UUID().uuidString).app")
        defer {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: previous)
        }
        try fm.copyItem(at: source, to: staging)
        let stagedServer = staging.appendingPathComponent("Contents/MacOS/mac-control-mcp")
        guard let stagedBundle = Bundle(url: staging),
              stagedBundle.bundleIdentifier == PrivacyPane.helperBundleID,
              stagedBundle.infoDictionary?["CFBundleVersion"] as? String == version,
              fm.isExecutableFile(atPath: stagedServer.path) else {
            throw InstallFailure(description: String(localized: "The MacControlHelper.app copy is incomplete, so it was not installed."))
        }

        let hadPrevious = fm.fileExists(atPath: destination.path)
        if hadPrevious { try fm.moveItem(at: destination, to: previous) }
        do {
            try fm.moveItem(at: staging, to: destination)
        } catch {
            if hadPrevious { try? fm.moveItem(at: previous, to: destination) }
            throw error
        }
        if hadPrevious { try? fm.removeItem(at: previous) }
        return !hadPrevious
    }

    private static func bundleInfoDictionary(at bundle: URL) -> [String: Any]? {
        let infoURL = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let propertyList = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let info = propertyList as? [String: Any] else { return nil }
        return info
    }

    // MARK: Running programs

    // The PATH that the managed tools need: Colima calls limactl and docker.
    static var managedEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = [paths.runtimeBin.path, paths.lima.appendingPathComponent("bin").path, "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            .joined(separator: ":")
        env["DOCKER_CONFIG"] = paths.dockerConfig.path
        return env
    }

    static func run(_ program: String, _ arguments: [String], environment: [String: String]? = nil,
                    timeout: TimeInterval = 120) async throws -> RunResult {
        try await Task.detached(priority: .userInitiated) {
            try runProcess(program, arguments, environment: environment, timeout: timeout, outputLimit: 200_000)
        }.value
    }

    // Finds a command the way the user's login shell would, since apps start with a short PATH.
    static func locate(_ command: String) async -> String? {
        let result = try? await run("/bin/zsh", ["-lc", #"command -v -- "$1""#, "zsh", command], timeout: 20)
        guard let path = result?.stdout.split(separator: "\n").last.map(String.init),
              result?.exitCode == 0, path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    // Runs a client's CLI inside the login shell, so tools it needs, such as node, are found.
    static func runInLoginShell(_ program: String, _ arguments: [String], timeout: TimeInterval = 60) async throws -> RunResult {
        try await run("/bin/zsh", ["-lc", #""$0" "$@""#, program] + arguments, timeout: timeout)
    }

    // MARK: Downloads

    // Downloads a file and keeps it only if its SHA-256 matches the manifest.
    static func fetch(_ download: Download) async throws -> URL {
        try FileManager.default.createDirectory(at: paths.downloads, withIntermediateDirectories: true)
        let target = paths.downloads.appendingPathComponent(download.url.lastPathComponent)
        if FileManager.default.fileExists(atPath: target.path), Checksum.matches(target, download.sha256) { return target }
        let (temporary, response) = try await URLSession.shared.download(from: download.url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: temporary)
            let host = download.url.host ?? "?"
            throw InstallFailure(description: String(localized: "Could not download \(download.name) from \(host)."))
        }
        guard Checksum.matches(temporary, download.sha256) else {
            try? FileManager.default.removeItem(at: temporary)
            throw InstallFailure(description: String(localized: "\(download.name) did not match its expected checksum, so it was not installed. Try again later, or update MacControl."))
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temporary, to: target)
        return target
    }

    // MARK: Managed Colima

    static var managedColimaInstalled: Bool {
        (try? String(contentsOf: paths.marker, encoding: .utf8)) == installedVersions
            && FileManager.default.isExecutableFile(atPath: paths.colima.path)
            && FileManager.default.isExecutableFile(atPath: paths.docker.path)
            && FileManager.default.isExecutableFile(atPath: paths.lima.appendingPathComponent("bin/limactl").path)
    }

    static func installManagedColima(cpu: CPU, progress: @escaping @Sendable (String) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.runtimeBin, withIntermediateDirectories: true)

        progress(String(localized: "Downloading \(Manifest.lima(cpu).name)…"))
        let lima = try await fetch(Manifest.lima(cpu))
        try? fm.removeItem(at: paths.lima)
        try fm.createDirectory(at: paths.lima, withIntermediateDirectories: true)
        try await check(run("/usr/bin/tar", ["-xzf", lima.path, "-C", paths.lima.path]), String(localized: "unpack Lima"))

        progress(String(localized: "Downloading \(Manifest.colima(cpu).name)…"))
        let colima = try await fetch(Manifest.colima(cpu))
        try? fm.removeItem(at: paths.colima)
        try fm.copyItem(at: colima, to: paths.colima)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.colima.path)

        progress(String(localized: "Downloading \(Manifest.dockerCLI(cpu).name)…"))
        let docker = try await fetch(Manifest.dockerCLI(cpu))
        let unpacked = paths.downloads.appendingPathComponent("docker-unpacked")
        try? fm.removeItem(at: unpacked)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try await check(run("/usr/bin/tar", ["-xzf", docker.path, "-C", unpacked.path, "docker/docker"]), String(localized: "unpack the Docker CLI"))
        try? fm.removeItem(at: paths.docker)
        try fm.moveItem(at: unpacked.appendingPathComponent("docker/docker"), to: paths.docker)
        try? fm.removeItem(at: unpacked)

        try installedVersions.write(to: paths.marker, atomically: true, encoding: .utf8)
        progress(String(localized: "Installed \(installedVersions)."))
    }

    // Whether MacControl's VM exists, by either of two signals: Colima listing the profile, or the profile
    // folder on disk. Using both means a moved or broken Colima never makes the VM look deleted.
    static func colimaProfileExists() async -> Bool {
        if FileManager.default.fileExists(atPath: paths.colimaProfileFolder.path) { return true }
        guard managedColimaInstalled,
              let listed = try? await run(paths.colima.path, ["list", "--profile", colimaProfile, "--json"],
                                          environment: managedEnvironment, timeout: 30) else { return false }
        return listed.exitCode == 0 && listed.stdout.contains("\"name\":\"\(colimaProfile)\"")
    }

    static func colimaRunning() async -> Bool {
        guard managedColimaInstalled else { return false }
        let status = try? await run(paths.colima.path, ["status", "--profile", colimaProfile], environment: managedEnvironment, timeout: 30)
        return status?.exitCode == 0
    }

    private static let mountKey = "colimaMounts"

    static func colimaMounts(workspace: URL, readOnly: [URL]) -> [String] {
        ["\(resolvedPath(workspace)):w"] + readOnly.map { resolvedPath($0) }
    }

    // Whether the VM was last started with these folders. mac-exec starts it again with the same ones, so a
    // changed workspace reaches the VM only when this app restarts it.
    static func colimaShares(workspace: URL, readOnly: [URL]) -> Bool {
        UserDefaults.standard.stringArray(forKey: mountKey) == colimaMounts(workspace: workspace, readOnly: readOnly)
    }

    // Starts the MacControl Colima profile, sharing only the workspace (read-write) and the read-only folders.
    // A running profile is restarted when the shared folders changed.
    static func startColima(workspace: URL, readOnly: [URL], cpu: CPU, progress: @escaping @Sendable (String) -> Void) async throws {
        let mounts = colimaMounts(workspace: workspace, readOnly: readOnly)
        if await colimaRunning(), colimaShares(workspace: workspace, readOnly: readOnly) { return }
        if await colimaRunning() {
            progress(String(localized: "Restarting the sandbox VM with the new shared folders…"))
            _ = try? await run(paths.colima.path, ["stop", "--profile", colimaProfile], environment: managedEnvironment, timeout: 180)
        } else {
            progress(String(localized: "Starting the sandbox VM (this takes a minute the first time)…"))
        }
        try FileManager.default.createDirectory(at: paths.dockerConfig, withIntermediateDirectories: true)
        var arguments = ["start", "--profile", colimaProfile, "--runtime", "docker", "--vm-type", "vz",
                         "--cpu", "2", "--memory", "4", "--disk", "30"]
        if cpu == .appleSilicon { arguments += ["--arch", "aarch64"] }
        for mount in mounts { arguments += ["--mount", mount] }
        try await check(run(paths.colima.path, arguments, environment: managedEnvironment, timeout: 900), String(localized: "start Colima"))
        UserDefaults.standard.set(mounts, forKey: mountKey)
    }

    // MARK: Apple container

    static var appleContainerInstalled: Bool { FileManager.default.isExecutableFile(atPath: paths.appleContainer.path) }

    // Downloads Apple's signed installer, checks its checksum and that Apple's Containerization team signed it,
    // then opens it in Installer, where the user confirms and authenticates.
    static func openAppleContainerInstaller(progress: @escaping @Sendable (String) -> Void) async throws {
        progress(String(localized: "Downloading \(Manifest.appleContainer.name)…"))
        let package = try await fetch(Manifest.appleContainer)
        let signature = try await run("/usr/sbin/pkgutil", ["--check-signature", package.path], timeout: 60)
        guard signature.exitCode == 0, signature.stdout.contains("(\(Manifest.appleContainerTeamID))"),
              signature.stdout.contains("Notarization: trusted by the Apple notary service") else {
            throw InstallFailure(description: String(localized: "The Apple container installer is not signed and notarized by Apple, so it was not opened."))
        }
        progress(String(localized: "Opening the installer. Follow its steps, then come back to MacControl."))
        _ = try await run("/usr/bin/open", ["-a", "Installer", package.path], timeout: 30)
    }

    static func startAppleContainer() async throws {
        let status = try? await run(paths.appleContainer.path, ["system", "status"], timeout: 30)
        if status?.exitCode == 0 { return }
        try await check(run(paths.appleContainer.path, ["system", "start", "--enable-kernel-install"], timeout: 900), String(localized: "start Apple container"))
    }

    // MARK: Sandbox image

    static func runtime(for choice: RuntimeChoice) -> ContainerRuntime {
        switch choice {
        case .appleContainer:
            return ContainerRuntime(kind: .apple, program: paths.appleContainer.path, environment: ProcessInfo.processInfo.environment)
        case .existingDocker(let docker):
            return ContainerRuntime(kind: .docker, program: docker, environment: ProcessInfo.processInfo.environment)
        case .managedColima:
            var env = managedEnvironment
            env["DOCKER_HOST"] = "unix://" + paths.colimaSocket.path
            return ContainerRuntime(kind: .docker, program: paths.docker.path, environment: env)
        }
    }

    static func imagePresent(_ runtime: ContainerRuntime) async -> Bool {
        let result = try? await run(runtime.program, runtime.imageExistsArguments(image), environment: runtime.environment, timeout: 30)
        return result?.exitCode == 0
    }

    static func buildImage(_ runtime: ContainerRuntime, progress: @escaping @Sendable (String) -> Void) async throws {
        progress(String(localized: "Building the sandbox image (a few minutes the first time)…"))
        try await check(run(runtime.program, runtime.buildArguments(image: image, context: paths.sandboxContext.path),
                            environment: runtime.environment, timeout: 1800), String(localized: "build the sandbox image"))
    }

    // Runs one throwaway container the way mac-exec does, to prove the whole path works.
    static func smokeTest(_ runtime: ContainerRuntime, workspace: URL) async throws {
        let probe = ".maccontrol-probe-\(UUID().uuidString.prefix(8))"
        let run = SandboxRun(name: "mac-exec-check-\(UUID().uuidString.lowercased())", image: image,
                             workspace: resolvedPath(workspace), readOnly: [], workdir: "/workspace",
                             command: "id -u && touch \(probe) && rm \(probe)")
        let result = try await self.run(runtime.program, try runtime.runArguments(run), environment: runtime.environment, timeout: 300)
        guard result.exitCode == 0, result.stdout.split(separator: "\n").first == "1000" else {
            throw InstallFailure(description: String(localized: "The sandbox test container failed: \(String(result.stderr.suffix(600)))"))
        }
    }

    private static func check(_ result: RunResult, _ action: String) throws {
        guard result.exitCode == 0, !result.timedOut else {
            let detail = (result.stderr.isEmpty ? result.stdout : result.stderr).suffix(800)
            let reason = String(detail)
            throw InstallFailure(description: result.timedOut
                ? String(localized: "Could not \(action) (it took too long): \(reason)")
                : String(localized: "Could not \(action): \(reason)"))
        }
    }
}
