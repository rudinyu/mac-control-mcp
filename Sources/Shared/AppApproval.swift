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

    var isValid: Bool { bundleID.map { AppAccessPolicy.isValidBundleIdentifier($0) && $0 == $0.lowercased() } ?? true }

    /// Agents never operate MacControl itself, or they could answer for the person.
    var isMacControl: Bool { bundleID.map { $0 == "tw.com.eaman.maccontrol" || $0.hasPrefix("tw.com.eaman.maccontrol.") } ?? false }
}

/// The person's answers. Only MacControl.app writes them.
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
        if always.contains(target) { return .allowed }
        if target != .screen, decision(.screen, for: process) == .allowed { return .allowed }
        return .undecided
    }

    mutating func record(_ answer: Answer, target: AppApprovalTarget, process: ActivityProcess) {
        guard target.isValid, !target.isMacControl else { return }
        sessions.removeAll { $0.process == process && $0.target == target }
        switch answer {
        case .always: if !always.contains(target) { always.append(target) }
        case .session: sessions.append(Session(process: process, target: target, allowed: true))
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

enum AppApprovalStore {
    private static let fileName = "app-approvals.json"
    private static let requestDirectoryName = "app-approval-requests"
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
        guard let directory = try requestDirectory(baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: requestDirectoryName)
        }
        try CurtainPrivateFile.writeAtomically(try JSONEncoder().encode(request), to: file(request.process, in: directory))
    }

    static func withdraw(for process: ActivityProcess, at baseDirectory: URL? = nil) {
        guard let directory = try? requestDirectory(baseDirectory, create: false) else { return }
        try? FileManager.default.removeItem(at: file(process, in: directory))
    }

    /// Open questions of running Helpers, oldest first.
    static func requests(at baseDirectory: URL? = nil, now: Date = Date()) -> [AppApprovalRequest] {
        guard let directory = try? requestDirectory(baseDirectory, create: false),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { url -> AppApprovalRequest? in
            guard url.pathExtension == "json", let data = try? CurtainPrivateFile.read(url, maxBytes: 4096),
                  let request = try? JSONDecoder().decode(AppApprovalRequest.self, from: data),
                  url.lastPathComponent == "\(request.process.pid).json",
                  request.isCurrent(at: now), request.process.isRunning else { return nil }
            return request
        }.sorted { $0.askedAt < $1.askedAt }
    }

    private static func file(_ process: ActivityProcess, in directory: URL) -> URL {
        directory.appendingPathComponent("\(process.pid).json", isDirectory: false)
    }

    private static func requestDirectory(_ baseDirectory: URL?, create: Bool) throws -> URL? {
        guard let parent = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: create) else { return nil }
        let directory = parent.appendingPathComponent(requestDirectoryName, isDirectory: true)
        if create { try CurtainPrivateFile.ensurePrivateDirectory(directory) }
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        try CurtainPrivateFile.verifyDirectory(directory, permissions: 0o700)
        return directory
    }
}
