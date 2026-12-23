import AppKit
import CoreGraphics
import Foundation
import ServiceManagement

@MainActor
final class SetupModel: ObservableObject {
    // One model drives the window and the menu bar item.
    static let shared = SetupModel()

    private let paths = AppPaths()
    private let defaults = UserDefaults.standard
    let cpu = RuntimeSelection.currentCPU()
    let macOSMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    @Published var location: StepState = .unknown
    @Published var clients: [Client: StepState] = [:]
    @Published var clientPrograms: [Client: String] = [:]
    @Published var runtimeChoice: RuntimeChoice?
    @Published var runtime: StepState = .unknown
    @Published var image: StepState = .unknown
    @Published var log: [String] = []
    @Published var busy = false
    @Published var manualCommands: [String] = []
    // Clients whose current entry was written with older settings and should be updated.
    @Published var staleClients: Set<Client> = []
    // Clients that are turned off but still have this app's servers.
    @Published var stillConnected: Set<Client> = []
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published var hasChecked = false
    @Published private(set) var appAccessPolicyState: AppAccessPolicyStoreState = AppAccessPolicyStore.load()
    @Published private(set) var appAccessPolicyEntries: [AppAccessPolicyAppEntry] = []
    @Published private(set) var appAccessPolicySaveError: String?
    // Called when Set Up finishes with everything ready, so the window can step aside.
    var onReady: (() -> Void)?

    private var appAccessPolicyRunningApps: [AppAccessPolicyRunningApp] = []

    @Published var enableExec: Bool { didSet { defaults.set(enableExec, forKey: "enableExec"); clientsChanged() } }
    @Published var allowHost: Bool { didSet { defaults.set(allowHost, forKey: "allowHost"); clientsChanged() } }
    @Published var workspacePath: String { didSet { defaults.set(workspacePath, forKey: "workspace"); clientsChanged() } }

    init() {
        enableExec = defaults.object(forKey: "enableExec") as? Bool ?? true
        allowHost = defaults.bool(forKey: "allowHost")
        workspacePath = defaults.string(forKey: "workspace")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("AgentWorkspace").path
        reloadAppAccessPolicy()
    }

    private func reloadAppAccessPolicy() {
        let state = AppAccessPolicyStore.load()
        appAccessPolicyState = state
        let policy: AppAccessPolicy?
        if case .managed(let loadedPolicy) = state { policy = loadedPolicy }
        else { policy = nil }
        appAccessPolicyEntries = AppAccessPolicyEditor.entries(
            runningApps: appAccessPolicyRunningApps, policy: policy)
    }

    func refreshAppAccessPolicyApps() {
        appAccessPolicyRunningApps = NSWorkspace.shared.runningApplications.compactMap { application in
            guard application.activationPolicy == .regular,
                  let bundleIdentifier = application.bundleIdentifier,
                  AppAccessPolicy.isValidBundleIdentifier(bundleIdentifier) else { return nil }
            return AppAccessPolicyRunningApp(displayName: application.localizedName ?? bundleIdentifier,
                                             bundleIdentifier: bundleIdentifier)
        }
        reloadAppAccessPolicy()
    }

    func setAppAccessGrant(_ operation: AppAccessPolicyOperation,
                           for bundleIdentifier: String,
                           allowed: Bool) {
        appAccessPolicySaveError = nil
        let state = AppAccessPolicyStore.load()
        guard case .managed(let policy) = state else {
            reloadAppAccessPolicy()
            appAccessPolicySaveError = String(localized: "The access policy changed. Review its current state before editing grants.")
            return
        }
        do {
            let updatedPolicy = try AppAccessPolicyEditor.updating(
                policy: policy, bundleIdentifier: bundleIdentifier,
                operation: operation, allowed: allowed)
            try AppAccessPolicyStore.save(updatedPolicy)
            appAccessPolicyState = .managed(updatedPolicy)
            appAccessPolicyEntries = AppAccessPolicyEditor.entries(
                runningApps: appAccessPolicyRunningApps, policy: updatedPolicy)
        } catch {
            let message = String(localized: "Could not save the app access policy: \(error.localizedDescription)")
            reloadAppAccessPolicy()
            appAccessPolicySaveError = message
        }
    }

    func enableManagedAppAccessPolicyAfterConfirmation() {
        appAccessPolicySaveError = nil
        let state = AppAccessPolicyStore.load()
        guard let policy = AppAccessPolicyEditor.managedPolicyAfterLegacyConfirmation(
            state: state, confirmed: true) else {
            reloadAppAccessPolicy()
            appAccessPolicySaveError = String(localized: "The access policy changed. Review its current state before switching modes.")
            return
        }
        do {
            try AppAccessPolicyStore.save(policy)
            appAccessPolicyState = .managed(policy)
            appAccessPolicyEntries = AppAccessPolicyEditor.entries(
                runningApps: appAccessPolicyRunningApps, policy: policy)
        } catch {
            let message = String(localized: "Could not save the app access policy: \(error.localizedDescription)")
            reloadAppAccessPolicy()
            appAccessPolicySaveError = message
        }
    }

    var workspace: URL { URL(fileURLWithPath: (workspacePath as NSString).expandingTildeInPath) }

    func isEnabled(_ client: Client) -> Bool { defaults.object(forKey: "use." + client.rawValue) as? Bool ?? true }

    // Turning a client on connects it; turning it off removes this app's servers from it.
    func setEnabled(_ client: Client, _ on: Bool) async {
        defaults.set(on, forKey: "use." + client.rawValue)
        objectWillChange.send()
        if on { await connect(client) } else { await disconnect(client) }
    }

    var detectedClients: [Client] { Client.allCases.filter { clients[$0] != nil } }
    var enabledClients: [Client] { detectedClients.filter(isEnabled) }

    var summary: Summary {
        Summary.of(steps: [location, runtime, image] + enabledClients.compactMap { clients[$0] }, busy: busy, hasChecked: hasChecked,
                   isTranslocated: isTranslocated, staleClients: staleClients.count, enabledClients: enabledClients.count,
                   helperPermissionsMissing: helperPermissionsMissing,
                   oldServersRunning: !oldServers.clients.isEmpty || oldServers.unknown > 0, enableExec: enableExec)
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            note(String(localized: "Could not change Open at Login: \(error.localizedDescription)"))
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    var workspaceProblem: String? {
        mountRejection(workspace, home: FileManager.default.homeDirectoryForCurrentUser, protected: [paths.bundle])
    }

    static var setupLog: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacControl/setup.log")
    }
    static var auditLog: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/mac-exec/audit.log")
    }

    // `show: false` writes only to the setup log, for lines that mean nothing to the user.
    func note(_ line: String, show: Bool = true) {
        if show { log.append(line) }
        let file = Self.setupLog
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stamped = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: stamped)
        } else {
            try? stamped.write(to: file)
        }
    }

    // MARK: Help, logs, and the sandbox VM

    var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    // MARK: Permissions of MacControlHelper

    struct HelperPermissions: Equatable {
        let accessibility: Bool
        let screenRecording: Bool
        var complete: Bool { accessibility && screenRecording }
    }

    // Desktop clients run mac-control on its own behalf, so macOS asks for the permissions in the name of
    // MacControlHelper. Command-line clients get them from the terminal app instead. Checked with Claude
    // Desktop 2026-10: it starts servers through Claude.app/Contents/Helpers/disclaimer, and mac_status
    // there reports the helper's permissions. The Codex app is assumed to behave the same.
    @Published var helperPermissions: HelperPermissions?
    @Published var helperScreenRecordingRequestAttempted = false
    @Published var macControlScreenRecordingRequestAttempted = false
    // Clients still running mac-control or mac-exec from before MacControl was updated.
    @Published var oldServers = RunningServers.Old(clients: [], unknown: 0)
    var oldServersMessage: String? {
        if oldServers.clients.isEmpty && oldServers.unknown == 0 { return nil }
        var names = oldServers.clients
        if oldServers.unknown > 0 { names.append(String(localized: "another agent app")) }
        let list = ListFormatter.localizedString(byJoining: names)
        return String(localized: "Still using the previous version of MacControl: \(list). Quit and reopen these apps, or start a new session.")
    }

    func checkOldServers() {
        oldServers = RunningServers.old(programs: [paths.controlServer, paths.bundledControlServer, paths.execServer])
        if let message = oldServersMessage { note(message, show: false) }
    }
    // Set when the permissions turned on while MacControl was running: desktop clients need a restart.
    @Published var helperGrantedThisRun = false
    var needsHelperPermissions: Bool { enabledClients.contains(.claudeDesktop) || enabledClients.contains(.codex) }
    var helperPermissionsMissing: Bool { needsHelperPermissions && helperPermissions?.complete == false }

    var accessibilityPaneName: String {
        switch PrivacyPane.accessibilitySection(macOSVersion: ProcessInfo.processInfo.operatingSystemVersion) {
        case .accessibility: return String(localized: "Accessibility")
        case .deviceControlAndDataAccess: return String(localized: "Device Control and Data Access")
        case .systemAndAppProtectionOverride: return String(localized: "System & App Protection Override")
        }
    }

    // The helper is started through Launch Services, so macOS checks the helper itself rather than MacControl.
    private func ensureControlHelperInstalled() throws {
        if try Installer.installControlHelper() {
            // The previous release stored this after asking for the embedded helper's permissions. The
            // external app is a new TCC client, so let macOS ask for its permissions once as well.
            defaults.removeObject(forKey: "askedForHelperPermissions")
        }
    }

    private func runHelper(_ arguments: [String], timeout: TimeInterval, background: Bool = true) async -> Bool {
        do {
            try ensureControlHelperInstalled()
        } catch {
            note(String(localized: "Could not install MacControlHelper.app: \(error.localizedDescription)"))
            return false
        }
        var openArguments = ["-W", "-n"]
        if background { openArguments.append("-g") }
        openArguments += [paths.controlHelperApp.path, "--args"] + arguments
        guard FileManager.default.fileExists(atPath: paths.controlServer.path),
              let result = try? await Installer.run("/usr/bin/open", openArguments, timeout: timeout) else { return false }
        return result.exitCode == 0
    }

    func checkHelperPermissions() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("maccontrol-permissions-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        guard await runHelper(["--check-permissions", file.path], timeout: 30) else { helperPermissions = nil; return }
        // `open -W` can return before a helper this quick has written its answer, so wait briefly for the file.
        for _ in 0..<25 where !FileManager.default.fileExists(atPath: file.path) {
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let data = try? Data(contentsOf: file),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] else {
            helperPermissions = nil
            return
        }
        let checked = HelperPermissions(accessibility: info["accessibility"] == true,
                                        screenRecording: info["screen_recording"] == true)
        if checked.complete, helperPermissions?.complete == false { helperGrantedThisRun = true }
        if !checked.complete { helperGrantedThisRun = false }
        helperPermissions = checked
    }

    func restoreAgentDisplayWindows() async {
        // While control is handed to the user this app holds the input lock, so the Helper could only time out.
        let handoff = UserHandoffCoordinator.shared
        guard !handoff.isPaused, !handoff.isChanging else {
            note(String(localized: "MacControl input is paused, so parked windows were not moved. Return control to MacControl, then restore them. The restore record was kept."))
            return
        }
        note(String(localized: "Asking MacControlHelper to restore windows tracked by MacControl.app…"))
        let restored = await runHelper(["--restore-agent-displays"], timeout: 45)
        note(restored
             ? String(localized: "MacControlHelper completed the local agent-display restore request. Check the saved status in the menu bar.")
             : String(localized: "MacControlHelper could not complete local recovery. Check Accessibility permission, unlock the session, and turn Screen Curtain off. The restore record was kept."))
    }

    // macOS does not let an app turn these on. Ask the installed Helper to request each permission, then
    // take the user to the relevant settings section if either permission still needs their approval.
    func requestHelperPermissions() async {
        if defaults.bool(forKey: "askedForHelperPermissions") {
            await checkHelperPermissions()
            if defaults.bool(forKey: "askedForHelperPermissions") {
                if let destination = PrivacyPane.nextUnapprovedPermission(
                    accessibilityGranted: helperPermissions?.accessibility == true,
                    screenRecordingGranted: helperPermissions?.screenRecording == true) {
                    openPrivacyPane(destination)
                }
                return
            }
        }
        note(String(localized: "Asking macOS for permissions for MacControlHelper…"))
        // Only a request that ran counts, so Set Up tries again after a failure. Remove clears this setting.
        if await runHelper(["--request-permissions"], timeout: 60, background: false) { defaults.set(true, forKey: "askedForHelperPermissions") }
        await checkHelperPermissions()
        if let destination = PrivacyPane.nextUnapprovedPermission(
            accessibilityGranted: helperPermissions?.accessibility == true,
            screenRecordingGranted: helperPermissions?.screenRecording == true) {
            openPrivacyPane(destination)
        }
    }

    // MacControl uses Screen Recording for its screenshot editor, so request access in this app's TCC identity.
    func requestMacControlScreenRecording() {
        note(String(localized: "Asking macOS for Screen Recording access for MacControl…"))
        _ = CGRequestScreenCaptureAccess()
        macControlScreenRecordingRequestAttempted = true
    }

    // External desktop MCP hosts may run the installed helper without being listed as a built-in client.
    // Keep this action Screen Recording-only so it does not repeat a working Accessibility permission flow.
    func requestHelperScreenRecording() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        note(String(localized: "Asking macOS for Screen Recording access for MacControlHelper…"))
        // Let Launch Services foreground the helper for this explicit user action; do not use `open -g`.
        let helperLaunchFinished = await runHelper(["--request-screen-recording"], timeout: 60, background: false)
        await checkHelperPermissions()
        helperScreenRecordingRequestAttempted = helperLaunchFinished
        if helperLaunchFinished { openPrivacyPane(.screenRecording) }
    }

    func revealHelperApp() {
        reveal(paths.controlHelperApp)
    }

    // A newer release on GitHub, if any. Only the public release list is read; nothing is sent about this Mac.
    @Published var availableUpdate: (version: String, page: URL)?
    static let releasesAPI = URL(string: "https://api.github.com/repos/rudinyu/mac-control-mcp/releases/latest")!

    // Only the network call is throttled; the last release seen is kept, so the banner survives a relaunch
    // and disappears once this copy is up to date.
    func checkForUpdate(force: Bool = false) async {
        let last = defaults.double(forKey: "lastUpdateCheck")
        if force || Date().timeIntervalSince1970 - last > 24 * 3600 {
            var request = URLRequest(url: Self.releasesAPI, timeoutInterval: 15)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let release = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = release["tag_name"] as? String,
               let page = release["html_url"] as? String {
                defaults.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
                defaults.set(tag, forKey: "latestReleaseTag")
                defaults.set(page, forKey: "latestReleasePage")
            }
        }
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        guard let tag = defaults.string(forKey: "latestReleaseTag"),
              let page = defaults.string(forKey: "latestReleasePage").flatMap(URL.init(string:)),
              page.scheme == "https", page.host == "github.com",
              AppVersion.isNewer(tag, than: current) else { availableUpdate = nil; return }
        availableUpdate = (tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")), page)
    }

    @Published var vmDetail: String?
    @Published var vmRunning = false

    // Start and Stop work for the runtimes MacControl installed itself: its Colima VM and Apple container.
    var canControlVM: Bool {
        switch runtimeChoice {
        case .managedColima: return Installer.managedColimaInstalled
        case .appleContainer: return Installer.appleContainerInstalled
        default: return false
        }
    }

    func refreshVM() async {
        if runtimeChoice == .appleContainer {
            guard canControlVM else { vmDetail = nil; vmRunning = false; return }
            // A status command that could not run says nothing about the service, so show nothing.
            guard let status = try? await Installer.run(paths.appleContainer.path, ["system", "status"], timeout: 30) else {
                vmDetail = nil; vmRunning = false; return
            }
            vmRunning = status.exitCode == 0
            vmDetail = vmRunning
                ? String(localized: "Apple container is running.")
                : String(localized: "Apple container is stopped. It starts by itself when an agent needs it.")
            return
        }
        guard canControlVM,
              let result = try? await Installer.run(paths.colima.path, ["list", "--profile", Installer.colimaProfile, "--json"],
                                                    environment: Installer.managedEnvironment, timeout: 30),
              let line = result.stdout.split(separator: "\n").first,
              let info = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            vmDetail = nil
            vmRunning = false
            return
        }
        vmRunning = (info["status"] as? String) == "Running"
        let cpus = info["cpus"] as? Int ?? 0
        let gigabytes = Int(((info["memory"] as? NSNumber)?.doubleValue ?? 0) / 1_073_741_824)
        vmDetail = vmRunning
            ? String(localized: "Linux VM running: \(cpus) CPUs, \(gigabytes) GB memory")
            : String(localized: "Linux VM stopped. It starts by itself when an agent needs it.")
    }

    func stopVM() async {
        guard canControlVM, !busy else { return }
        busy = true
        defer { busy = false }
        if runtimeChoice == .appleContainer {
            note(String(localized: "Stopping Apple container…"))
            _ = try? await Installer.run(paths.appleContainer.path, ["system", "stop"], timeout: 180)
        } else {
            note(String(localized: "Stopping the Linux VM…"))
            _ = try? await Installer.run(paths.colima.path, ["stop", "--profile", Installer.colimaProfile],
                                         environment: Installer.managedEnvironment, timeout: 180)
        }
        await refreshVM()
    }

    func startVM() async {
        guard canControlVM, !busy else { return }
        busy = true
        defer { busy = false }
        await setUpRuntime()
        await refreshVM()
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func reveal(_ file: URL) {
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            NSWorkspace.shared.open(file.deletingLastPathComponent())
        }
    }

    func openLog(_ file: URL) {
        if FileManager.default.fileExists(atPath: file.path) { NSWorkspace.shared.open(file) } else { reveal(file) }
    }

    func openWeb(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }

    // Removes everything MacControl added to this Mac, except the workspace and the logs, which may hold
    // the user's own work. Each step is checked; on any failure nothing is reported as removed and the
    // app stays open so the user can retry. On success the app is shown in Finder and quits, so nothing
    // it runs can write its settings back.
    func removeEverything() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // Checks that could stop the removal run before anything is changed.
        // The workspace can never be inside the support folder (mountRejection refuses ~/Library), but check
        // anyway, since the user's files must survive.
        if isSame(resolvedPath(workspace), orInside: resolvedPath(paths.support)) {
            note(String(localized: "Nothing was removed: the workspace is inside MacControl's support folder. Choose another workspace first."))
            return
        }
        note(String(localized: "Removing MacControl from this Mac…"))
        var failures: [String] = []
        for client in detectedClients {
            await disconnect(client)
            if clients[client]?.isFailed == true { failures.append(client.rawValue) }
        }
        // In the user's own Docker or in Apple container, only the sandbox image is MacControl's; the runtime
        // stays. An image that cannot be checked because the runtime is not running is left, and noted.
        if let choice = runtimeChoice, RuntimeSelection.removalDeletesImage(choice, appleContainerInstalled: Installer.appleContainerInstalled) {
            let runtime = Installer.runtime(for: choice)
            let ready = (try? await Installer.run(runtime.program, runtime.readyArguments(), environment: runtime.environment, timeout: 30))?.exitCode == 0
            if !ready {
                note(String(localized: "\(choice.label) is not running, so the sandbox image was left in it."))
            } else if await Installer.imagePresent(runtime) {
                _ = try? await Installer.run(runtime.program, runtime.removeImageArguments(Installer.image), environment: runtime.environment, timeout: 120)
                if await Installer.imagePresent(runtime) { failures.append(String(localized: "the sandbox image")) }
            }
        }
        // A VM that is already gone counts as removed, so a retry after a partial removal can finish. It is
        // only gone when neither Colima nor the disk still shows it, and the tools that can delete it are
        // kept until then.
        if await Installer.colimaProfileExists() {
            let deleted = Installer.managedColimaInstalled
                ? try? await Installer.run(paths.colima.path, ["delete", "--profile", Installer.colimaProfile, "--force"],
                                           environment: Installer.managedEnvironment, timeout: 300)
                : nil
            let stillThere = await Installer.colimaProfileExists()
            if deleted?.exitCode != 0 || stillThere {
                failures.append(String(localized: "the Linux VM"))
            }
        }
        // Permissions given to MacControlHelper go too. Entries the user added by hand for an older copy
        // may remain; System Settings can remove those.
        for service in ["Accessibility", "ScreenCapture"] {
            _ = try? await Installer.run("/usr/bin/tccutil", ["reset", service, PrivacyPane.helperBundleID], timeout: 30)
        }
        // Check whether Screen Recording remains before removing the standalone helper from Application Support.
        await checkHelperPermissions()
        let screenRecordingLeft = helperPermissions?.screenRecording == true
        if failures.isEmpty, FileManager.default.fileExists(atPath: paths.support.path) {
            do { try FileManager.default.removeItem(at: paths.support) } catch { failures.append(String(localized: "MacControl's support files")) }
        }
        guard failures.isEmpty else {
            let list = ListFormatter.localizedString(byJoining: failures)
            note(String(localized: "Could not remove \(list). The other steps may already be done; fix the problem and click Remove again."))
            return
        }
        if openAtLogin { setOpenAtLogin(false) }
        // tccutil may leave Screen Recording on (seen on macOS 26), so show the user where to turn it off.
        if let domain = Bundle.main.bundleIdentifier { defaults.removePersistentDomain(forName: domain) }
        note(String(localized: "Removed. Your workspace and logs were kept. Move MacControl from Applications to the Trash to finish."))
        if screenRecordingLeft {
            note(String(localized: "macOS kept Screen Recording on for MacControlHelper. Select it in System Settings and click – to remove it."))
            openPrivacyPane(.screenRecording)
        }
        NSWorkspace.shared.activateFileViewerSelecting([paths.bundle])
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        // AppKit can write the window position back after the first removal.
        if let domain = Bundle.main.bundleIdentifier { defaults.removePersistentDomain(forName: domain) }
        NSApp.terminate(nil)
    }

    // MARK: Checks

    func refresh() async {
        guard !busy else { return }
        checkLocation()
        await checkRuntime()
        await detectClients()
        await checkHelperPermissions()
        checkOldServers()
        hasChecked = true
        await checkForUpdate()
    }

    // macOS runs a quarantined app that was not moved into place by Finder from a random read-only copy.
    var isTranslocated: Bool { paths.bundle.path.contains("/AppTranslocation/") }

    func checkLocation() {
        if isTranslocated {
            location = .needsAction(String(localized: "macOS is running a protected copy of MacControl. Quit it, drag MacControl into Applications in Finder, then open it from there."))
            return
        }
        location = paths.bundle.path.hasPrefix("/Applications/")
            ? .done(String(localized: "Installed in \(paths.bundle.deletingLastPathComponent().path)"))
            : .needsAction(String(localized: "Move MacControl to the Applications folder, so clients keep finding it."))
    }

    private func requireUsableWorkspace() throws {
        if let problem = workspaceProblem { throw InstallFailure(description: String(localized: "The workspace cannot be used: \(problem)")) }
    }

    // The servers as clients should run them, with this app's current settings.
    var servers: [ServerSpec] {
        var list = [ServerSpec(name: "mac-control", command: paths.controlServer.path, environment: [:])]
        if enableExec, let choice = runtimeChoice {
            var env = ["MAC_EXEC_WORKSPACE": workspace.path]
            switch choice {
            case .appleContainer:
                env["MAC_EXEC_RUNTIME"] = "apple"
                env["MAC_EXEC_CONTAINER"] = paths.appleContainer.path
            case .existingDocker(let docker):
                env["MAC_EXEC_DOCKER"] = docker
            case .managedColima:
                env["MAC_EXEC_DOCKER"] = paths.docker.path
                env["MAC_EXEC_DOCKER_HOST"] = "unix://" + paths.colimaSocket.path
                // Lets mac-exec start the VM again after a restart, without opening this app.
                env["MAC_EXEC_COLIMA"] = paths.colima.path
                env["MAC_EXEC_COLIMA_PROFILE"] = Installer.colimaProfile
                env["MAC_EXEC_COLIMA_PATH"] = Installer.managedEnvironment["PATH"]
                env["MAC_EXEC_COLIMA_DOCKER_CONFIG"] = paths.dockerConfig.path
            }
            if allowHost { env["MAC_EXEC_ALLOW_HOST"] = "1" }
            list.append(ServerSpec(name: "mac-exec", command: paths.execServer.path, environment: env))
        }
        return list
    }

    // This app's servers that the user turned off, so clients connected earlier must stop running them.
    var droppedServers: [String] { enableExec ? [] : ["mac-exec"] }

    var claudeDesktopConfig: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    }

    func detectClients() async {
        var found: [Client: StepState] = [:]
        var stale: Set<Client> = []
        var leftover: Set<Client> = []
        func record(_ client: Client, connected: Bool, hasEntry: Bool) {
            let status = ClientStatus.of(locationReady: location.isDone, enabled: isEnabled(client), connected: connected, hasEntry: hasEntry)
            found[client] = status.state
            if status.stale { stale.insert(client) }
            if status.leftover { leftover.insert(client) }
        }
        if FileManager.default.fileExists(atPath: "/Applications/Claude.app") || FileManager.default.fileExists(atPath: claudeDesktopConfig.path) {
            let current = try? Data(contentsOf: claudeDesktopConfig)
            record(.claudeDesktop, connected: ClientConfig.claudeDesktopMatches(current, servers: servers, dropping: droppedServers),
                   hasEntry: ClientConfig.claudeDesktopHasServers(current))
        }
        for (client, command) in [(Client.claudeCode, "claude"), (Client.codex, "codex")] {
            guard let program = await Installer.locate(command) else { continue }
            clientPrograms[client] = program
            let hasEntry = defaults.string(forKey: fingerprintKey(client)) != nil
            record(client, connected: hasEntry ? await cliConnected(client, program) : false, hasEntry: hasEntry)
        }
        clients = found
        staleClients = stale
        stillConnected = leftover
    }

    // Updates every client that was connected with older settings.
    func applySettings() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // The VM keeps sharing the old workspace until it is restarted, so restart it before clients use it.
        if enableExec, runtimeChoice == .managedColima, Installer.managedColimaInstalled,
           !Installer.colimaShares(workspace: workspace, readOnly: []) {
            await setUpRuntime()
            guard runtime.isDone else { return }
        }
        for client in staleClients.sorted(by: { $0.rawValue < $1.rawValue }) { await connect(client) }
        await checkRuntime()
    }

    // Settings a client was last connected with. Codex hides environment values when it lists servers,
    // so changed settings are detected by comparing against this record instead.
    private var fingerprint: String {
        servers.map { server in
            ([server.name, server.command] + server.environment.keys.sorted().map { "\($0)=\(server.environment[$0]!)" })
                .joined(separator: "\u{1f}")
        }.joined(separator: "\u{1e}")
    }

    private func fingerprintKey(_ client: Client) -> String { "connected." + client.rawValue }

    // A CLI client counts as connected when every server is registered with this app's helper path and
    // the settings have not changed since.
    private func cliConnected(_ client: Client, _ program: String) async -> Bool {
        guard defaults.string(forKey: fingerprintKey(client)) == fingerprint else { return false }
        for server in servers {
            let name = client == .codex ? server.codexName : server.name
            guard let result = try? await Installer.runInLoginShell(program, ["mcp", "get", name], timeout: 30),
                  result.exitCode == 0, result.stdout.contains(server.command) else { return false }
        }
        for name in droppedServers.map({ client == .codex ? $0.replacingOccurrences(of: "-", with: "_") : $0 }) {
            if let result = try? await Installer.runInLoginShell(program, ["mcp", "get", name], timeout: 30),
               result.exitCode == 0, ClientConfig.describesAppCommand(result.stdout) { return false }
        }
        return true
    }

    private func clientsChanged() {
        Task {
            await checkRuntime()
            await detectClients()
        }
    }

    func checkRuntime() async {
        guard enableExec else {
            runtime = .notNeeded(String(localized: "Sandboxed commands are turned off"))
            image = .notNeeded(String(localized: "Not needed"))
            return
        }
        let override = defaults.string(forKey: "runtimeOverride")
        let forced = RuntimeSelection.override(override) != nil
        let choice = await RuntimeSelection.choose(
            override: override,
            remembered: defaults.string(forKey: "runtime").flatMap(RuntimeChoice.init(stored:)).flatMap { $0.programExists ? $0 : nil },
            hasOlderColima: FileManager.default.fileExists(atPath: paths.colima.path), cpu: cpu, macOSMajor: macOSMajor
        ) {
            guard let docker = await Installer.locate("docker"),
                  let info = try? await Installer.run(docker, ["info", "--format", "{{.ServerVersion}}"], timeout: 20),
                  info.exitCode == 0 else { return nil }
            return docker
        }
        runtimeChoice = choice
        var reachable = false
        switch choice {
        case .appleContainer:
            reachable = Installer.appleContainerInstalled
            runtime = reachable
                ? .done(String(localized: "Ready. Each command runs in its own small VM (Apple container)."))
                : .needsAction(String(localized: "Apple's container tool needs to be installed. MacControl downloads Apple's signed installer."))
        case .existingDocker(let docker):
            let info = try? await Installer.run(docker, ["info", "--format", "{{.ServerVersion}}"], timeout: 20)
            reachable = info?.exitCode == 0
            runtime = reachable
                ? .done(String(localized: "Ready. Uses the Docker already running on this Mac (\(docker))."))
                : .needsAction(String(localized: "The Docker at \(docker) is not running. Start Docker Desktop, OrbStack, or Colima, then reopen this window."))
        case .managedColima:
            if !Installer.managedColimaInstalled {
                runtime = .needsAction(FileManager.default.fileExists(atPath: paths.colima.path)
                    ? String(localized: "This version of MacControl comes with newer versions of Colima, Lima, and the Docker CLI. Click Set Up to install them (about 80 MB).")
                    : String(localized: "No running Docker was found, so MacControl will download a small Linux VM (about 80 MB). If you use Docker Desktop or OrbStack, start it and reopen this window instead."))
            } else if !Installer.colimaShares(workspace: workspace, readOnly: []) {
                runtime = .needsAction(String(localized: "The Linux VM still shares the previous workspace. Click Set Up or Apply to restart it with \(workspace.path)."))
            } else {
                // A stopped VM is fine: mac-exec starts it when an agent needs it.
                reachable = await Installer.colimaRunning()
                runtime = .done(reachable
                    ? String(localized: "Ready. A Linux VM managed by MacControl runs your commands.")
                    : String(localized: "Ready. The Linux VM is stopped and starts by itself when needed."))
            }
        }
        // Remembered only once it works, so a Mac that first had no Docker can still pick one started later.
        if runtime.isDone, !forced { defaults.set(choice.stored, forKey: "runtime") }
        await refreshVM()
        let imageReady = String(localized: "Ready. Linux tools such as Python, Node.js, and git are installed.")
        if reachable {
            let present = await Installer.imagePresent(Installer.runtime(for: choice))
            defaults.set(present, forKey: "imageReady")
            image = present ? .done(imageReady) : .needsAction(String(localized: "Needs to be built once. This takes a few minutes."))
        } else if runtime.isDone, defaults.bool(forKey: "imageReady") {
            // The image cannot be checked while the VM is stopped; use the last check.
            image = .done(imageReady)
        } else {
            image = .notNeeded(String(localized: "Waits for the sandbox"))
        }
    }

    // MARK: Actions

    func setUpEverything() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if enableExec {
            await setUpRuntime()
            if runtime.isDone { await setUpImage() }
        }
        for client in enabledClients where location.isDone && !(clients[client]?.isDone ?? false) {
            await connect(client)
        }
        // The first time, macOS shows its own prompts; after that it does not, so open System Settings instead.
        if location.isDone, helperPermissionsMissing {
            await requestHelperPermissions()
        }
        busy = false
        await refresh()
        if summary.level == .ready { onReady?() }
    }

    func setUpRuntime() async {
        guard let choice = runtimeChoice else { return }
        if let problem = workspaceProblem {
            runtime = .failed(String(localized: "The workspace cannot be used: \(problem)"))
            return
        }
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let progress: @Sendable (String) -> Void = { line in Task { @MainActor in self.note(line); self.runtime = .working(line) } }
        do {
            switch choice {
            case .appleContainer:
                if !Installer.appleContainerInstalled {
                    try await Installer.openAppleContainerInstaller(progress: progress)
                    progress(String(localized: "Waiting for the Apple container installer to finish…"))
                    guard await waitForAppleContainerInstall() else {
                        runtime = .needsAction(String(localized: "Finish the Apple container installer, then click Set Up again."))
                        return
                    }
                    note(String(localized: "Apple container is installed. Continuing setup."))
                }
                progress(String(localized: "Starting Apple container…"))
                try await Installer.startAppleContainer()
            case .existingDocker:
                break
            case .managedColima:
                if !Installer.managedColimaInstalled { try await Installer.installManagedColima(cpu: cpu, progress: progress) }
                try await Installer.startColima(workspace: workspace, readOnly: [], cpu: cpu, progress: progress)
            }
            runtime = .done(String(localized: "\(choice.label) is ready"))
        } catch {
            runtime = .failed(String(describing: error))
            note(String(localized: "Error: \(String(describing: error))"))
        }
    }

    // Continues setup by itself once the installer has put the container command in place. It stops waiting
    // when the installer quits without installing it, or after an hour, so Set Up is never stuck.
    private func waitForAppleContainerInstall() async -> Bool {
        let started = Date()
        var sawInstaller = false
        while Date().timeIntervalSince(started) < 3600, !Task.isCancelled {
            if Installer.appleContainerInstalled { return true }
            let running = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.installer").isEmpty
            if running { sawInstaller = true }
            // Allow the installer some time to open before taking "not running" to mean it was closed.
            if !running, sawInstaller || Date().timeIntervalSince(started) > 30 {
                try? await Task.sleep(for: .seconds(3))
                return Installer.appleContainerInstalled
            }
            try? await Task.sleep(for: .seconds(2))
        }
        return Installer.appleContainerInstalled
    }

    func setUpImage() async {
        guard let choice = runtimeChoice else { return }
        let runtime = Installer.runtime(for: choice)
        let progress: @Sendable (String) -> Void = { line in Task { @MainActor in self.note(line); self.image = .working(line) } }
        do {
            try requireUsableWorkspace()
            if !(await Installer.imagePresent(runtime)) { try await Installer.buildImage(runtime, progress: progress) }
            progress(String(localized: "Testing the sandbox…"))
            try await Installer.smokeTest(runtime, workspace: workspace)
            image = .done(String(localized: "Ready. The sandbox passed its test."))
            defaults.set(true, forKey: "imageReady")
            note(String(localized: "Sandbox test passed."))
        } catch {
            image = .failed(String(describing: error))
            note(String(localized: "Error: \(String(describing: error))"))
        }
    }

    func connect(_ client: Client) async {
        // Install before writing the standalone helper path into a client's configuration.
        guard location.isDone else {
            clients[client] = .needsAction(String(localized: "Move MacControl to Applications first, then connect."))
            return
        }
        clients[client] = .working(String(localized: "Connecting…"))
        do {
            try ensureControlHelperInstalled()
            if enableExec { try requireUsableWorkspace() }
            switch client {
            case .claudeDesktop:
                try connectClaudeDesktop()
            case .claudeCode, .codex:
                try await connectCLI(client)
            }
            note(String(localized: "Connected \(client.rawValue). \(client.reloadHint)"))
        } catch {
            clients[client] = .failed(String(describing: error))
            note(String(localized: "Error: \(String(describing: error))"))
            return
        }
        await detectClients()
    }

    func disconnect(_ client: Client) async {
        clients[client] = .working(String(localized: "Disconnecting…"))
        do {
            switch client {
            case .claudeDesktop:
                let fm = FileManager.default
                if fm.fileExists(atPath: claudeDesktopConfig.path) {
                    let existing = try Data(contentsOf: claudeDesktopConfig)
                    let removed = try ClientConfig.removeFromClaudeDesktop(existing)
                    if removed != existing {
                        try keepOriginal(existing, of: claudeDesktopConfig)
                        try removed.write(to: claudeDesktopConfig.resolvingSymlinksInPath(), options: .atomic)
                    }
                }
            case .claudeCode, .codex:
                // Without its CLI the client cannot run the servers, so there is nothing left to remove.
                if let program = clientPrograms[client] {
                    // `mcp get` fails both for a missing server and for a broken CLI, so first make sure the CLI
                    // works; only then does a failing `get` mean the server is not registered.
                    let list = try await Installer.runInLoginShell(program, ["mcp", "list"], timeout: 120)
                    guard list.exitCode == 0 else {
                        throw ConfigFailure(description: String(localized: "\(client.rawValue) did not answer (\(list.stderr.suffix(200))), so nothing was removed. Try again."))
                    }
                    for name in ClientConfig.managedNames {
                        let serverName = client == .codex ? name.replacingOccurrences(of: "-", with: "_") : name
                        try await removeAppServer(serverName, from: client, program)
                    }
                }
                defaults.removeObject(forKey: fingerprintKey(client))
            }
            note(String(localized: "Disconnected \(client.rawValue). \(client.reloadHint)"))
        } catch {
            clients[client] = .failed(String(describing: error))
            note(String(localized: "Error: \(String(describing: error))"))
            return
        }
        await detectClients()
    }

    // Removes one of this app's servers from a CLI client. Fails when it is still registered afterwards.
    private func removeAppServer(_ serverName: String, from client: Client, _ program: String) async throws {
        // Ask whether the server exists instead of reading error text, which varies by version.
        func registered() async throws -> Bool {
            try await Installer.runInLoginShell(program, ["mcp", "get", serverName], timeout: 30).exitCode == 0
        }
        let entry = try await Installer.runInLoginShell(program, ["mcp", "get", serverName], timeout: 30)
        guard entry.exitCode == 0 else { return }
        // An entry with the same name that runs something else, such as a source build, is kept.
        guard ClientConfig.describesAppCommand(entry.stdout) else {
            note(String(localized: "Kept \(serverName) in \(client.rawValue), since it does not run MacControl."))
            return
        }
        let arguments = ClientConfig.removeCommand(serverName, codex: client == .codex)
        let result = try await Installer.runInLoginShell(program, arguments)
        if try await registered() {
            throw ConfigFailure(description: String(localized: "\(client.rawValue) still has \(serverName) after removing it: \(result.stderr.suffix(300))"))
        }
    }

    private func connectClaudeDesktop() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: claudeDesktopConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A file that exists but cannot be read is an error, never a reason to start a new file.
        let existing: Data? = fm.fileExists(atPath: claudeDesktopConfig.path) ? try Data(contentsOf: claudeDesktopConfig) : nil
        let merged = try ClientConfig.mergeClaudeDesktop(existing, servers: servers, dropping: droppedServers)
        guard existing != merged else { return }
        if let existing { try keepOriginal(existing, of: claudeDesktopConfig) }
        // Written through a symbolic link, such as one into a dotfiles folder, instead of replacing the link.
        try merged.write(to: claudeDesktopConfig.resolvingSymlinksInPath(), options: .atomic)
    }

    private func connectCLI(_ client: Client) async throws {
        guard let program = clientPrograms[client] else {
            let wasConnectedWith = defaults.string(forKey: fingerprintKey(client)) ?? ""
            let removals = droppedServers.filter { wasConnectedWith.contains($0 + "\u{1f}") }.map {
                ClientConfig.displayCommand(client == .codex ? "codex" : "claude", ClientConfig.removeCommand($0, codex: client == .codex))
            }
            manualCommands = removals + servers.flatMap { server in
                (client == .codex ? ClientConfig.codexCommands(server) : ClientConfig.claudeCodeCommands(server))
                    .dropFirst().map { ClientConfig.displayCommand(client == .codex ? "codex" : "claude", $0) }
            }
            throw ConfigFailure(description: String(localized: "\(client.rawValue) was not found. Run the commands shown below in Terminal."))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let codexFile = home.appendingPathComponent(".codex/config.toml").resolvingSymlinksInPath()
        func read(_ url: URL) -> Data? { try? Data(contentsOf: url) }
        let claudeFile = home.appendingPathComponent(".claude.json")
        for name in droppedServers {
            try await removeAppServer(client == .codex ? name.replacingOccurrences(of: "-", with: "_") : name, from: client, program)
        }
        for server in servers {
            let commands = client == .codex ? ClientConfig.codexCommands(server) : ClientConfig.claudeCodeCommands(server)
            // The CLIs cannot replace an entry, so the old one is removed first, and put back if the new one is refused.
            let oldClaudeEntry = client == .claudeCode
                ? ClientConfig.claudeCodeEntry(read(claudeFile), name: server.name) : .absent
            let codexBefore = client == .codex ? read(codexFile) : nil
            _ = try? await Installer.runInLoginShell(program, commands[0]) // removing an entry that does not exist is fine
            let codexAfterRemoval = client == .codex ? read(codexFile) : nil
            let result = try await Installer.runInLoginShell(program, commands[1])
            guard result.exitCode == 0 else {
                let restored: Bool?     // nil when there was nothing to put back
                switch oldClaudeEntry {
                case .restorable(let entry):
                    // The removal may itself have failed, leaving the old entry in place. Read from the user
                    // configuration itself, since `mcp get` would also find an entry of the same name in a project.
                    // Any entry there counts, since Claude Code may have rewritten it in its own form.
                    if ClientConfig.claudeCodeEntry(read(claudeFile), name: server.name) != .absent {
                        restored = true
                        break
                    }
                    let added = try? await Installer.runInLoginShell(program, ["mcp", "add-json", "--scope", "user", server.name, entry])
                    restored = added?.exitCode == 0
                case .notRestorable:
                    restored = false
                case .absent:
                    if let codexBefore, codexBefore != codexAfterRemoval {
                        // Only when nothing else, such as the refused command, changed the file meanwhile.
                        restored = read(codexFile) == codexAfterRemoval && (try? codexBefore.write(to: codexFile, options: .atomic)) != nil
                    } else {
                        restored = nil
                    }
                }
                let reason = String(result.stderr.suffix(400))
                switch restored {
                case true?:
                    throw ConfigFailure(description: String(localized: "\(client.rawValue) refused the server \(server.name), so its previous entry was put back: \(reason)"))
                case false?:
                    throw ConfigFailure(description: String(localized: "\(client.rawValue) refused the server \(server.name), and its previous entry could not be put back, so add it again yourself: \(reason)"))
                case nil:
                    throw ConfigFailure(description: String(localized: "\(client.rawValue) refused the server \(server.name): \(reason)"))
                }
            }
        }
        if client == .codex, servers.contains(where: { $0.name == "mac-exec" }) { try setCodexExecTimeout() }
        defaults.set(fingerprint, forKey: fingerprintKey(client))
    }

    // Sandbox commands may run for up to 600 seconds, longer than Codex allows tools by default.
    private func setCodexExecTimeout() throws {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml").resolvingSymlinksInPath()
        guard let toml = try? String(contentsOf: file, encoding: .utf8) else { return }
        let updated = ClientConfig.setCodexServerOption(toml, server: "mac_exec", key: "tool_timeout_sec", value: "620")
        guard updated != toml else { return }
        try keepOriginal(Data(toml.utf8), of: file)
        try updated.write(to: file, atomically: true, encoding: .utf8)
    }

    // Saves the file as it was before MacControl first changed it, and keeps that copy on later changes.
    private func keepOriginal(_ data: Data, of file: URL) throws {
        let backup = file.appendingPathExtension("before-maccontrol")
        if !FileManager.default.fileExists(atPath: backup.path) { try data.write(to: backup, options: .atomic) }
    }

    func moveToApplications() {
        let fm = FileManager.default
        let target = URL(fileURLWithPath: "/Applications").appendingPathComponent(paths.bundle.lastPathComponent)
        let staging = URL(fileURLWithPath: "/Applications").appendingPathComponent(".MacControl-\(UUID().uuidString).app")
        do {
            try fm.copyItem(at: paths.bundle, to: staging)
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
            NSWorkspace.shared.openApplication(at: target, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        } catch {
            try? fm.removeItem(at: staging)
            location = .failed(String(localized: "Could not copy MacControl to Applications: \(error.localizedDescription). Drag it there in Finder instead."))
        }
    }

    func openPrivacyPane(_ destination: PrivacyPane.Destination) {
        if let url = PrivacyPane.settingsURL(for: destination, macOSVersion: ProcessInfo.processInfo.operatingSystemVersion) {
            NSWorkspace.shared.open(url)
        }
    }

    func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = workspace.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url { workspacePath = url.path }
    }
}
