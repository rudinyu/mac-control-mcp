import Darwin
import Foundation

/// One run of a process. A later process given the same PID has a different start time.
struct ActivityProcess: Codable, Hashable {
    let pid: Int32
    let startSeconds: Int64
    let startMicroseconds: Int32

    init(pid: Int32, startSeconds: Int64, startMicroseconds: Int32) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    /// The process now running with this PID, or nil when there is none or it cannot be read.
    init?(pid: Int32) {
        guard pid > 0, let info = Self.info(pid) else { return nil }
        self.init(pid: pid, startSeconds: Int64(info.pbi_start_tvsec), startMicroseconds: Int32(info.pbi_start_tvusec))
    }

    static var current: ActivityProcess? { ActivityProcess(pid: getpid()) }
    var isRunning: Bool { ActivityProcess(pid: pid) == self }

    static func parent(of pid: Int32) -> Int32? { info(pid).map { Int32(bitPattern: $0.pbi_ppid) } }

    fileprivate static func info(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_pid == UInt32(pid) else { return nil }
        return info
    }
}

/// When the person at the Mac last used each app. MacControl.app writes it; every Helper reads it before it acts.
/// Times are system uptime. It holds no key, text, window title, or pointer position.
struct UserActivityRecord: Codable, Equatable {
    struct AppUse: Codable, Equatable {
        let process: ActivityProcess
        let at: TimeInterval
    }

    static let maximumApps = 64

    let writer: ActivityProcess
    /// Any app may have been used up to this time: monitoring had not started, or the app used is not known.
    private(set) var unknownUntil: TimeInterval
    private(set) var lastActivity: TimeInterval
    private(set) var apps: [AppUse] = []
    var frontmost: ActivityProcess?
    /// When MacControl.app last confirmed that it was watching. An old time means it hangs, so nothing here is certain.
    var checkedAt: TimeInterval

    static let heartbeatSeconds: TimeInterval = 5
    static let staleAfterSeconds: TimeInterval = 15

    func isStale(at now: TimeInterval) -> Bool { abs(now - checkedAt) > Self.staleAfterSeconds }

    init(writer: ActivityProcess, startedAt: TimeInterval, frontmost: ActivityProcess?) {
        self.writer = writer
        unknownUntil = startedAt
        lastActivity = startedAt
        checkedAt = startedAt
        self.frontmost = frontmost
    }

    /// The person used the Mac. An empty list means no app was used, as when only the pointer moved;
    /// nil means the app could not be identified, so every app counts as used.
    mutating func noteUse(of processes: Set<ActivityProcess>?, at time: TimeInterval) {
        lastActivity = max(lastActivity, time)
        guard let processes else {
            unknownUntil = max(unknownUntil, time)
            return
        }
        for process in processes {
            let latest = max(time, lastUse(of: process) ?? time)
            apps.removeAll { $0.process == process }
            apps.append(AppUse(process: process, at: latest))
        }
        guard apps.count > Self.maximumApps else { return }
        apps.sort { $0.at < $1.at }
        // A forgotten app must not look unused, so its time becomes the time up to which nothing is known.
        while apps.count > Self.maximumApps { unknownUntil = max(unknownUntil, apps.removeFirst().at) }
    }

    /// Records the person's latest keyboard, click, and pointer events. Keys go to the app in front and a click to the
    /// app under the pointer; moving the pointer uses no app. An app that is nil could not be identified. Input that a
    /// running foreground action can explain is the agent's own only in the app that action works on.
    mutating func noteInput(_ input: LocalInputTimes, agentPeriods: [AgentInputPeriod] = [],
                            keyboardApps: @autoclosure () -> [ActivityProcess?],
                            clickApps: @autoclosure () -> [ActivityProcess?]) {
        func explaining(_ kind: AgentInputPeriod.Input, _ time: TimeInterval) -> [AgentInputPeriod] {
            agentPeriods.filter { $0.explainsInput(kind, at: time) }
        }
        if let pointer = input.pointer, explaining(.pointer, pointer).isEmpty { noteUse(of: [], at: pointer) }
        if let keyboard = input.keyboard {
            noteUse(ofAny: keyboardApps(), at: keyboard, explainedBy: explaining(.keyboard, keyboard))
        }
        if let click = input.click {
            noteUse(ofAny: clickApps(), at: click, explainedBy: explaining(.pointer, click))
        }
    }

    private mutating func noteUse(ofAny apps: [ActivityProcess?], at time: TimeInterval, explainedBy periods: [AgentInputPeriod]) {
        let agentApps = Set(periods.compactMap(\.process))
        let used = apps.filter { app in app.map { !agentApps.contains($0) } ?? true }
        guard periods.isEmpty || !used.isEmpty else { return }
        noteUse(of: Set(used.compactMap { $0 }), at: time)
        if apps.isEmpty || used.contains(where: { $0 == nil }) { noteUse(of: nil, at: time) }
    }

    func lastUse(of process: ActivityProcess) -> TimeInterval? {
        apps.first { $0.process == process }?.at
    }

    var isValid: Bool {
        unknownUntil.isFinite && lastActivity.isFinite && apps.count <= Self.maximumApps && checkedAt.isFinite && apps.allSatisfy { $0.at.isFinite }
    }
}

/// When the newest event of each kind happened, or nil for a kind without a new event.
struct LocalInputTimes: Equatable {
    var keyboard: TimeInterval?
    /// Clicks, drags, and scrolling.
    var click: TimeInterval?
    /// Any mouse event, including a pointer that only moved.
    var pointer: TimeInterval?

    var isEmpty: Bool { keyboard == nil && click == nil && pointer == nil }
}

/// What an agent action would share with the person at the Mac.
enum UserActivityScope: Equatable {
    case none
    /// Input sent to one app in the background.
    case app(ActivityProcess)
    /// The real pointer, keyboard, clipboard, or the app in front.
    case desktop
}

/// Decides whether an agent may act now. The person keeps the app they are using, and only that app; an action that
/// needs the desktop itself waits until nobody is using the Mac.
enum UserActivityGate {
    /// How long an app in the background, or the one in front, is left alone after the person last used it.
    static let backgroundQuietSeconds: TimeInterval = 5
    static let frontmostQuietSeconds: TimeInterval = 30
    static let desktopQuietSeconds: TimeInterval = 30

    enum Decision: Equatable {
        case allow
        /// The person is using it; try again after this many seconds without use.
        case wait(seconds: Int)
        /// The person used it after the agent last looked, so what the agent knows may be wrong.
        case observeAgain
    }

    static func lastUse(_ record: UserActivityRecord, scope: UserActivityScope) -> TimeInterval? {
        switch scope {
        case .none: nil
        case .desktop: record.lastActivity
        case .app(let process): max(record.unknownUntil, record.lastUse(of: process) ?? record.unknownUntil)
        }
    }

    /// The clipboard is shared with every app, so borrowing it waits for a short pause in the person's work.
    static func clipboardWait(_ record: UserActivityRecord, now: TimeInterval) -> Int? {
        let elapsed = max(0, now - record.lastActivity)
        return elapsed < backgroundQuietSeconds ? max(1, Int((backgroundQuietSeconds - elapsed).rounded(.up))) : nil
    }

    /// Local use reaches the record at the next check, so a look this soon after it may show the app before the use.
    static let reportingDelaySeconds: TimeInterval = 0.5

    static func isOutdated(seenAt: TimeInterval, lastUse: TimeInterval) -> Bool {
        seenAt - reportingDelaySeconds <= lastUse
    }

    /// Whether what the agent saw, if anything, may be from before the person's last use.
    static func observationIsStale(_ record: UserActivityRecord, scope: UserActivityScope,
                                   observedAt: TimeInterval?) -> Bool {
        guard let used = lastUse(record, scope: scope) else { return false }
        if let observedAt { return isOutdated(seenAt: observedAt, lastUse: used) }
        // Nothing was observed, so nothing is out of date unless the person is known to have used the app.
        if case .app(let process) = scope { return record.lastUse(of: process) != nil }
        return record.lastActivity > record.unknownUntil
    }

    static func decide(_ record: UserActivityRecord, scope: UserActivityScope, observedAt: TimeInterval?,
                       requiresObservation: Bool, now: TimeInterval) -> Decision {
        guard let used = lastUse(record, scope: scope) else { return .allow }
        let quiet: TimeInterval
        switch scope {
        case .none: return .allow
        case .desktop: quiet = desktopQuietSeconds
        case .app(let process):
            quiet = record.frontmost == process && record.lastUse(of: process) != nil
                ? frontmostQuietSeconds : backgroundQuietSeconds
        }
        // A time ahead of the clock cannot be trusted, so it counts as use just now.
        let elapsed = max(0, now - used)
        if elapsed < quiet { return .wait(seconds: max(1, Int((quiet - elapsed).rounded(.up)))) }
        return requiresObservation && observationIsStale(record, scope: scope, observedAt: observedAt)
            ? .observeAgain : .allow
    }
}

/// A Helper's own actions, so MacControl.app does not mistake them for the person at the Mac.
struct AgentInputPeriod: Codable, Equatable {
    enum Input: String, Codable { case keyboard, pointer }

    let start: TimeInterval
    /// nil while the action is still running.
    var end: TimeInterval?
    /// The app the action works on, or nil when it is not known.
    let process: ActivityProcess?
    /// The real device the action uses, which macOS may count as local input.
    let input: Input?
    /// The action can bring apps other than its own to the front.
    let canActivateAnyApp: Bool

    static let inputMargin: TimeInterval = 0.05
    static let activationMargin: TimeInterval = 0.5
    /// A Helper that hangs in an action must not hide the person's input for good.
    static let maximumSeconds: TimeInterval = 60

    private func contains(_ time: TimeInterval, before: TimeInterval, after: TimeInterval) -> Bool {
        time >= start - before && time <= min(end ?? .infinity, start + Self.maximumSeconds) + after
    }

    func explainsInput(_ kind: Input, at time: TimeInterval) -> Bool {
        input == kind && contains(time, before: Self.inputMargin, after: Self.inputMargin)
    }

    func explainsActivation(of activated: ActivityProcess?, at time: TimeInterval) -> Bool {
        (canActivateAnyApp || (process != nil && process == activated)) && contains(time, before: 0, after: Self.activationMargin)
    }
}

/// Shows MacControl.app that a running Helper checks the person's activity itself. A Helper from before this feature
/// has none, and while one runs, MacControl.app keeps pausing every agent as it always did.
struct HelperActivityPresence: Codable, Equatable {
    static let currentVersion = 1
    static let maximumPeriods = 8

    let version: Int
    let process: ActivityProcess
    var periods: [AgentInputPeriod]
}

/// Private per-user files next to the user handoff state. Every reader fails with an error on a corrupt file, so
/// callers can refuse to act instead of assuming that nobody is using the Mac.
enum UserActivityStore {
    private static let recordName = "user-activity"
    private static let presenceDirectoryName = "helper-activity"
    private static let maximumRecordBytes = 16_384
    private static let maximumPresenceBytes = 4096

    static func write(_ record: UserActivityRecord, at baseDirectory: URL? = nil) throws {
        guard record.isValid, let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(EINVAL, path: recordName)
        }
        let data = try JSONEncoder().encode(record)
        guard data.count <= maximumRecordBytes else { throw CurtainPrivateFile.error(EFBIG, path: recordName) }
        try CurtainPrivateFile.writeAtomically(data, to: directory.appendingPathComponent(recordName, isDirectory: false))
    }

    /// nil when no running MacControl.app keeps the record, as before the app first ran or after it quit.
    static func read(at baseDirectory: URL? = nil,
                     isRunning: (ActivityProcess) -> Bool = { $0.isRunning }) throws -> UserActivityRecord? {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: false),
              let data = try CurtainPrivateFile.read(directory.appendingPathComponent(recordName, isDirectory: false),
                                                     maxBytes: maximumRecordBytes) else { return nil }
        let record = try JSONDecoder().decode(UserActivityRecord.self, from: data)
        guard record.isValid else { throw CurtainPrivateFile.error(EINVAL, path: recordName) }
        return isRunning(record.writer) ? record : nil
    }

    static func writePresence(_ presence: HelperActivityPresence, at baseDirectory: URL? = nil) throws {
        guard let directory = try presenceDirectory(baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: presenceDirectoryName)
        }
        let data = try JSONEncoder().encode(presence)
        guard data.count <= maximumPresenceBytes else { throw CurtainPrivateFile.error(EFBIG, path: presenceDirectoryName) }
        try CurtainPrivateFile.writeAtomically(data, to: presenceFile(presence.process.pid, in: directory))
    }

    /// nil when this run of the process has no readable presence.
    static func presence(of process: ActivityProcess, at baseDirectory: URL? = nil) -> HelperActivityPresence? {
        guard let directory = try? presenceDirectory(baseDirectory, create: false),
              let data = try? CurtainPrivateFile.read(presenceFile(process.pid, in: directory), maxBytes: maximumPresenceBytes),
              let presence = try? JSONDecoder().decode(HelperActivityPresence.self, from: data),
              presence.process == process, presence.version >= 1 else { return nil }
        return presence
    }

    /// Every Helper with a presence that still runs. Cheaper than looking through all processes.
    static func runningPresences(at baseDirectory: URL? = nil) -> [HelperActivityPresence] {
        guard let directory = try? presenceDirectory(baseDirectory, create: false),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { file in
            Int32(file.deletingPathExtension().lastPathComponent).flatMap(ActivityProcess.init(pid:))
                .flatMap { presence(of: $0, at: baseDirectory) }
        }
    }

    static func removePresence(of process: ActivityProcess, at baseDirectory: URL? = nil) {
        guard presence(of: process, at: baseDirectory) != nil,
              let directory = try? presenceDirectory(baseDirectory, create: false) else { return }
        _ = unlink(presenceFile(process.pid, in: directory).path)
    }

    /// Removes files whose process is gone, such as after a Helper was killed.
    static func removeAbandonedPresence(at baseDirectory: URL? = nil) {
        guard let directory = try? presenceDirectory(baseDirectory, create: false),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            guard let pid = Int32(file.deletingPathExtension().lastPathComponent), pid > 0 else { continue }
            if kill(pid, 0) != 0, errno == ESRCH { _ = unlink(file.path) }
        }
    }

    private static func presenceDirectory(_ baseDirectory: URL?, create: Bool) throws -> URL? {
        guard let root = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: create) else { return nil }
        let directory = root.appendingPathComponent(presenceDirectoryName, isDirectory: true)
        if create {
            try CurtainPrivateFile.ensurePrivateDirectory(directory)
        } else {
            var info = stat()
            if lstat(directory.path, &info) != 0, errno == ENOENT { return nil }
            try CurtainPrivateFile.verifyDirectory(directory)
        }
        return directory
    }

    private static func presenceFile(_ pid: Int32, in directory: URL) -> URL {
        directory.appendingPathComponent("\(pid).json", isDirectory: false)
    }
}

/// Finds the Helper processes this user is running now.
enum RunningHelpers {
    static let programName = "mac-control-mcp"
    /// A Helper needs a moment after it starts to write its presence.
    static let startupSeconds: TimeInterval = 2

    /// Whether a Helper from before MacControl 0.128.21 runs, which only stops for a pause of every agent.
    static func includeOlderOne(at baseDirectory: URL? = nil, now: Date = Date()) -> Bool {
        let count = proc_listallpids(nil, 0)
        var pids = [pid_t](repeating: 0, count: Int(max(count, 0)) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        // Without a process list an older Helper could go unseen, so assume there is one.
        guard count > 0, filled > 0 else { return true }
        return pids.prefix(Int(filled)).contains { pid in
            guard pid > 0, let info = ActivityProcess.info(pid), info.pbi_uid == geteuid(), info.pbi_status != UInt32(SZOMB),
                  name(info) == programName, let process = ActivityProcess(pid: pid) else { return false }
            return UserActivityStore.presence(of: process, at: baseDirectory) == nil
                && now.timeIntervalSince1970 - TimeInterval(info.pbi_start_tvsec) > startupSeconds
        }
    }

    /// Whether this process is a Helper, whose input events are an agent's and not the person's.
    static func isHelper(_ pid: Int32) -> Bool {
        ActivityProcess.info(pid).map { name($0) == programName } ?? false
    }

    private static func name(_ info: proc_bsdinfo) -> String {
        withUnsafeBytes(of: info.pbi_name) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
