import Foundation

/// What a person is asked to let agents use: one app, or the whole screen, which includes every app.
struct AppApprovalTarget: Codable, Hashable {
    /// Lowercased bundle identifier, or nil for the whole screen.
    let bundleID: String?

    static let screen = AppApprovalTarget(validated: nil)

    /// Fails for an app without a usable bundle identifier, which nobody could recognise again.
    init?(bundleID: String?) {
        guard let bundleID, AppAccessPolicy.isValidBundleIdentifier(bundleID) else { return nil }
        self.init(validated: bundleID.lowercased())
    }

    private init(validated: String?) { bundleID = validated }

    /// Common apps in which typing can start anything.
    var runsCommands: Bool {
        bundleID.map(["com.apple.terminal", "com.googlecode.iterm2", "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts",
                      "com.apple.dt.xcode", "com.microsoft.vscode", "dev.warp.warp-stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
                      "org.alacritty", "com.github.wez.wezterm", "com.todesktop.230313mzl4w4u92", "dev.zed.zed"].contains) ?? false
    }

    var isValid: Bool { bundleID.map { AppAccessPolicy.isValidBundleIdentifier($0) && $0 == $0.lowercased() } ?? true }

    /// Agents never operate MacControl itself, or they could answer for the person.
    var isMacControl: Bool { bundleID.map { $0 == "tw.com.eaman.maccontrol" || $0.hasPrefix("tw.com.eaman.maccontrol.") } ?? false }
}

/// The person's answers, given in their agent's client or in MacControl.app.
struct AppApprovals: Codable, Equatable {
    enum Decision: Equatable { case allowed, denied, undecided }
    enum Answer: Equatable { case always, session, deny }

    /// An answer for one running Helper, which is one agent connection. It ends with that process.
    struct Session: Codable, Equatable {
        let process: ActivityProcess
        let target: AppApprovalTarget
        let allowed: Bool
    }

    static let currentVersion = 1
    private(set) var version = AppApprovals.currentVersion
    private(set) var always: [AppApprovalTarget] = []
    private(set) var sessions: [Session] = []
    /// Missing in files written before the option existed.
    private var offersAlways: Bool?
    private var offersControlReturn: Bool?

    /// Whether the person turned on answers that outlast an agent connection. Without it no such answer counts.
    var allowsAlways: Bool { offersAlways ?? false }

    /// Whether the person may end a pause from their agent's conversation. MacControl.app also needs its own secret.
    var allowsControlReturn: Bool { offersControlReturn ?? false }
    mutating func setAllowsControlReturn(_ value: Bool) { offersControlReturn = value }

    /// Old lasting answers do not come back when the option is turned on again.
    mutating func setAllowsAlways(_ value: Bool) {
        if value != allowsAlways { always = [] }
        offersAlways = value
    }

    var isValid: Bool {
        version == Self.currentVersion && Set(always).count == always.count
            && (always + sessions.map(\.target)).allSatisfy { $0.isValid && !$0.isMacControl }
    }

    /// A refusal for this agent connection comes first; the whole screen includes every app that was not refused.
    func decision(_ target: AppApprovalTarget, for process: ActivityProcess) -> Decision {
        guard !target.isMacControl else { return .denied }
        if let answer = sessions.last(where: { $0.process == process && $0.target == target }) {
            return answer.allowed ? .allowed : .denied
        }
        if allowsAlways, always.contains(target) { return .allowed }
        if target != .screen, decision(.screen, for: process) == .allowed { return .allowed }
        return .undecided
    }

    mutating func record(_ answer: Answer, target: AppApprovalTarget, process: ActivityProcess) {
        guard target.isValid, !target.isMacControl else { return }
        sessions.removeAll { $0.process == process && $0.target == target }
        switch answer {
        case .always where allowsAlways: if !always.contains(target) { always.append(target) }
        case .always, .session: sessions.append(Session(process: process, target: target, allowed: true))
        case .deny: sessions.append(Session(process: process, target: target, allowed: false))
        }
    }

    /// Forgets every answer about a target, so agents have to ask again.
    mutating func forget(_ target: AppApprovalTarget) {
        always.removeAll { $0 == target }
        sessions.removeAll { $0.target == target }
    }

    mutating func removeEndedSessions(isRunning: (ActivityProcess) -> Bool = { $0.isRunning }) {
        sessions.removeAll { !isRunning($0.process) }
    }

    /// The per-app rules every tool already enforces, holding exactly what this agent connection may use.
    func policy(for process: ActivityProcess) -> AppAccessPolicyStoreState {
        if decision(.screen, for: process) == .allowed { return .legacy }
        let grant = AppAccessPolicyGrants(observation: true, backgroundInput: true, foregroundInput: true)
        let targets = Set(always + sessions.filter { $0.process == process }.map(\.target))
        let allowed = targets.filter { decision($0, for: process) == .allowed }.compactMap(\.bundleID)
        guard let policy = try? AppAccessPolicy(grantsByBundleIdentifier: Dictionary(uniqueKeysWithValues: allowed.map { ($0, grant) }))
        else { return .unavailable }
        return .managed(policy)
    }
}

/// One question from a Helper that MacControl.app shows. The agent's name is what the agent calls itself.
struct AppApprovalRequest: Codable, Equatable {
    let process: ActivityProcess
    let target: AppApprovalTarget
    let client: String
    let askedAt: Date

    static let expiresAfter: TimeInterval = 30 * 60

    func isCurrent(at now: Date) -> Bool {
        target.isValid && !target.isMacControl && client.count <= 200
            && now.timeIntervalSince(askedAt) < Self.expiresAfter && askedAt.timeIntervalSince(now) < 60
    }
}

/// The app that shows a question from `process`. No agent may use it until the person has answered.
struct AppApprovalHost: Codable, Equatable {
    let process: ActivityProcess
    let app: AppApprovalTarget
    let askedAt: Date

    /// How long a client gets to answer.
    static let waitSeconds: TimeInterval = 300

    func isCurrent(at now: Date) -> Bool {
        app.isValid && now.timeIntervalSince(askedAt) < Self.waitSeconds + 30 && askedAt.timeIntervalSince(now) < 60
    }
}

/// A question as the agent's own client shows it, through MCP elicitation.
struct ClientForm<Answer: Equatable> {
    enum Outcome: Equatable {
        case answered(Answer)
        /// Closed without a choice.
        case dismissed
        case unusable
    }

    let message: String
    /// The choices in the person's language, in the order shown. The client sends the chosen text back.
    let choices: [(label: String, answer: Answer)]
    /// What turning the question down means.
    let refusal: Answer

    /// Whether the client said that it can show a form. An empty declaration means forms, as in the first version.
    static func isSupported(initializeParams: [String: Any]) -> Bool {
        guard let capabilities = initializeParams["capabilities"] as? [String: Any],
              let elicitation = capabilities["elicitation"] as? [String: Any] else { return false }
        return elicitation.isEmpty || elicitation["form"] != nil
    }

    /// Claude Code declares forms, but Claude Desktop keeps its question without showing it, so nobody could answer
    /// before the call gives up. Another program that runs there can show questions itself.
    static func isHidden(clientName: String, hostBundleID: String?) -> Bool {
        hostBundleID?.lowercased() == "com.anthropic.claudefordesktop" && clientName.lowercased().hasPrefix("claude")
    }

    var parameters: [String: Any] {
        ["message": message,
         "requestedSchema": ["type": "object", "required": ["decision"],
                             "properties": ["decision": ["type": "string", "title": String(localized: "Your answer"), "enum": choices.map(\.label)] as [String: Any]]] as [String: Any]]
    }

    /// Only an exact choice allows anything.
    func outcome(_ result: [String: Any]) -> Outcome {
        switch result["action"] as? String {
        case "accept":
            guard let content = result["content"] as? [String: Any], let label = content["decision"] as? String,
                  let choice = choices.first(where: { $0.label == label }) else { return .unusable }
            return .answered(choice.answer)
        case "decline": return .answered(refusal)
        case "cancel": return .dismissed
        default: return .unusable
        }
    }
}

typealias AppApprovalForm = ClientForm<AppApprovals.Answer>

extension ClientForm where Answer == AppApprovals.Answer {
    init(target: AppApprovalTarget, appName: String?, offersAlways: Bool) {
        var lines: [String]
        if let bundleID = target.bundleID {
            lines = [String(localized: "Allow this agent to use “\(appName ?? bundleID)” (\(bundleID)) with MacControl?"),
                     String(localized: "It will be able to read this app’s windows, click and type in it, and paste your clipboard or files into it.")]
            if target.runsCommands {
                lines.append(String(localized: "This app can run commands, so allowing it gives access to everything you can access on this Mac."))
            }
        } else {
            lines = [String(localized: "Allow this agent to use the whole screen with MacControl?"),
                     String(localized: "It will be able to see everything on every display, even apps you did not allow. It will be able to click and type in every app except those.")]
        }
        message = lines.joined(separator: "\n\n")
        choices = [(String(localized: "Allow for This Session"), .session)]
            + (offersAlways ? [(String(localized: "Always Allow"), .always)] : [])
            + [(String(localized: "Don’t Allow"), .deny)]
        refusal = .deny
    }
}

enum ControlReturnAnswer: Equatable { case number(String), noneMatch, stayPaused }

/// Numbers to choose from. Which one is right stays in MacControl.app.
struct ControlReturnChallenge: Codable, Equatable {
    let round: Int
    let options: [String]
}

extension ClientForm where Answer == ControlReturnAnswer {
    /// Fixed text: nothing from the agent appears in it.
    static func controlReturn(_ challenge: ControlReturnChallenge) -> Self {
        let instruction = challenge.round == 1
            ? String(localized: "To return control, choose the number your authenticator app shows for MacControl now. A wrong number turns this off until you set it up again at the Mac, so choose “None of These” if it is not in the list.")
            : String(localized: "One more time: choose the new number your authenticator app shows for MacControl now.")
        return Self(message: [String(localized: "Return control to MacControl?"), instruction,
                              String(localized: "For 30 minutes, every connected agent will be able to use the apps you allowed on this Mac again. Do this only if nobody is using the Mac.")]
                        .joined(separator: "\n\n"),
                    // First, because a client may hide the end of a long list or choose the first entry by itself.
                    choices: [(String(localized: "Stay Paused"), .stayPaused), (String(localized: "None of These"), .noneMatch)]
                        + challenge.options.map { ("\($0.prefix(3)) \($0.dropFirst(3))", .number($0)) },
                    refusal: .stayPaused)
    }
}

enum AppApprovalStore {
    private static let fileName = "app-approvals.json"
    private static let requestDirectoryName = "app-approval-requests"
    private static let hostDirectoryName = "app-approval-hosts"
    private static let maxFileBytes = 262_144

    static func read(at baseDirectory: URL? = nil) throws -> AppApprovals {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: false) else { return AppApprovals() }
        let file = directory.appendingPathComponent(fileName, isDirectory: false)
        guard let data = try CurtainPrivateFile.read(file, maxBytes: maxFileBytes) else { return AppApprovals() }
        let approvals = try JSONDecoder().decode(AppApprovals.self, from: data)
        guard approvals.isValid else { throw CurtainPrivateFile.error(EINVAL, path: file.path) }
        return approvals
    }

    static func save(_ approvals: AppApprovals, at baseDirectory: URL? = nil) throws {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: fileName)
        }
        let data = try JSONEncoder().encode(approvals)
        guard data.count <= maxFileBytes else { throw CurtainPrivateFile.error(EFBIG, path: fileName) }
        try CurtainPrivateFile.writeAtomically(data, to: directory.appendingPathComponent(fileName, isDirectory: false))
    }

    /// Reads, changes, and saves the answers while no other process does. MacControl.app and every Helper save here.
    @discardableResult
    static func update(at baseDirectory: URL? = nil, _ change: (inout AppApprovals) -> Void) throws -> AppApprovals {
        try whileLocked(at: baseDirectory) {
            var approvals = try read(at: baseDirectory)
            approvals.removeEndedSessions()
            change(&approvals)
            try save(approvals, at: baseDirectory)
            return approvals
        }
    }

    /// Forgets every answer, also when the saved ones cannot be read. It waits for a save in progress, which
    /// would otherwise write the forgotten answers back.
    static func reset(at baseDirectory: URL? = nil) throws {
        try whileLocked(at: baseDirectory) { try save(AppApprovals(), at: baseDirectory) }
    }

    private static func whileLocked<Result>(at baseDirectory: URL?, _ body: () throws -> Result) throws -> Result {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: fileName)
        }
        let path = directory.appendingPathComponent("app-approvals.lock", isDirectory: false).path
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CurtainPrivateFile.error(errno, path: path) }
        defer { close(descriptor) }
        let deadline = Date().addingTimeInterval(2)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else { throw CurtainPrivateFile.error(errno, path: path) }
            usleep(20_000)
        }
        return try body()
    }

    /// The rules in force for a Helper: the person's managed list if there is one, else what they approved when asked.
    /// Answers that cannot be read allow nothing.
    static func policy(at baseDirectory: URL? = nil, process: ActivityProcess? = .current) -> AppAccessPolicyStoreState {
        let managed = AppAccessPolicyStore.load(at: baseDirectory)
        guard case .legacy = managed else { return managed }
        guard let process, let approvals = try? read(at: baseDirectory) else { return .unavailable }
        return approvals.policy(for: process)
    }

    // MARK: - Questions

    static func ask(_ request: AppApprovalRequest, at baseDirectory: URL? = nil) throws {
        try write(request, for: request.process, in: requestDirectoryName, at: baseDirectory)
    }

    static func withdraw(for process: ActivityProcess, at baseDirectory: URL? = nil) {
        remove(requestDirectoryName, for: process, at: baseDirectory)
    }

    /// Open questions of running Helpers, oldest first.
    static func requests(at baseDirectory: URL? = nil, now: Date = Date()) -> [AppApprovalRequest] {
        entries(requestDirectoryName, baseDirectory) { (request: AppApprovalRequest) in
            request.isCurrent(at: now) ? request.process : nil
        }.sorted { $0.askedAt < $1.askedAt }
    }

    /// Announces that an app shows this Helper's question. Has to succeed before the question is sent.
    static func protect(_ host: AppApprovalHost, at baseDirectory: URL? = nil) throws {
        try write(host, for: host.process, in: hostDirectoryName, at: baseDirectory)
    }

    static func unprotect(for process: ActivityProcess, at baseDirectory: URL? = nil) {
        remove(hostDirectoryName, for: process, at: baseDirectory)
    }

    /// Whether an app shows a question of any running Helper.
    static func isShowingQuestion(_ app: AppApprovalTarget, at baseDirectory: URL? = nil, now: Date = Date()) -> Bool {
        entries(hostDirectoryName, baseDirectory) { (host: AppApprovalHost) in
            host.app == app && host.isCurrent(at: now) ? host.process : nil
        }.isEmpty == false
    }

    // MARK: - One private file per Helper

    static func write<Entry: Encodable>(_ entry: Entry, for process: ActivityProcess, in name: String, at baseDirectory: URL?) throws {
        guard let directory = try directory(name, baseDirectory, create: true) else { throw CurtainPrivateFile.error(ENOENT, path: name) }
        try CurtainPrivateFile.writeAtomically(try JSONEncoder().encode(entry), to: file(process, in: directory))
    }

    static func remove(_ name: String, for process: ActivityProcess, at baseDirectory: URL?) {
        guard let directory = try? directory(name, baseDirectory, create: false) else { return }
        try? FileManager.default.removeItem(at: file(process, in: directory))
    }

    /// The entries in a directory that belong to a running Helper. The closure returns nil for an entry to leave out.
    static func entries<Entry: Decodable>(_ name: String, _ baseDirectory: URL?, owner: (Entry) -> ActivityProcess?) -> [Entry] {
        guard let directory = try? directory(name, baseDirectory, create: false),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { url in
            guard url.pathExtension == "json", let data = try? CurtainPrivateFile.read(url, maxBytes: 4096),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data), let process = owner(entry),
                  url.lastPathComponent == "\(process.pid).json", process.isRunning else { return nil }
            return entry
        }
    }

    private static func file(_ process: ActivityProcess, in directory: URL) -> URL {
        directory.appendingPathComponent("\(process.pid).json", isDirectory: false)
    }

    private static func directory(_ name: String, _ baseDirectory: URL?, create: Bool) throws -> URL? {
        guard let parent = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: create) else { return nil }
        let directory = parent.appendingPathComponent(name, isDirectory: true)
        if create { try CurtainPrivateFile.ensurePrivateDirectory(directory) }
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        try CurtainPrivateFile.verifyDirectory(directory, permissions: 0o700)
        return directory
    }
}
