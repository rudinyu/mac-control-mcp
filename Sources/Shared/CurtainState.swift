import Foundation
import Darwin

enum CurtainPhase: String, Equatable {
    case off
    case preparing
    case active
    case releasing
    case fault

    var blocksDesktopInput: Bool { self != .off }
    var allowsAccessibility: Bool { self == .active }
}

// A phase and its heartbeat age. Active or transitioning states that have not been confirmed recently
// count as a fault because a crashed or hung coordinator may have left the displays uncovered.
struct CurtainReading: Equatable {
    let recorded: CurtainPhase
    let stale: Bool

    var phase: CurtainPhase { stale ? .fault : recorded }
}

enum CurtainStateStore {
    static let heartbeatSeconds: TimeInterval = 1
    static let staleAfterSeconds: TimeInterval = 3

    // The URL overload is used only by the menu app's owner-marker adapter. Helper processes read
    // CurtainIPCStore instead and never inspect Application Support.
    static func reading(at url: URL, now: Date) -> CurtainReading {
        let data: Data
        do {
            guard let contents = try CurtainPrivateFile.read(url) else {
                return CurtainReading(recorded: .off, stale: false)
            }
            data = contents
        } catch {
            return CurtainReading(recorded: .fault, stale: false)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return CurtainReading(recorded: .fault, stale: false)
        }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first, let phase = CurtainPhase(rawValue: first) else {
            return CurtainReading(recorded: .fault, stale: false)
        }
        // Off needs no confirmation: nothing is covered, and every tool already works as without a curtain.
        if phase == .off { return CurtainReading(recorded: .off, stale: false) }
        guard lines.count > 1, let seconds = Double(lines[1]), seconds.isFinite else {
            return CurtainReading(recorded: phase, stale: true)
        }
        // A time ahead of the clock is accepted only by as much as a stale one would be, so a clock set
        // backwards cannot keep a dead curtain trusted.
        let age = now.timeIntervalSince1970 - seconds
        return CurtainReading(recorded: phase, stale: abs(age) > staleAfterSeconds)
    }

    static func write(_ phase: CurtainPhase, at url: URL, now: Date) throws {
        let directory = url.deletingLastPathComponent()
        try CurtainPrivateFile.ensurePrivateDirectory(directory)
        // Off is written without a time: it needs no confirmation, and servers from before the time was added
        // read only a bare phase, so they would otherwise see a fault and stay paused after the curtain is off.
        let text = phase == .off ? "off\n"
            : phase.rawValue + "\n" + String(format: "%.3f", now.timeIntervalSince1970) + "\n"
        try CurtainPrivateFile.writeAtomically(Data(text.utf8), to: url)
    }
}

enum CurtainTransitionFailure {
    /// The phase after a transition could not finish. A curtain that was off and never appeared is simply still off:
    /// reporting a fault would block every client until a person at the Mac cleared it. Anything else fails closed.
    static func phase(target: CurtainPhase, startedOff: Bool, panelsShown: Bool) -> CurtainPhase {
        target == .active && startedOff && !panelsShown ? .off : .fault
    }
}

/// How the curtain and a person who takes control share the displays and the input lock.
enum CurtainHandoffPolicy {
    enum Step: Equatable {
        /// Leave the displays as they are.
        case abandon
        /// Go on without taking the lock, which this app already holds for the person.
        case useHeldInputLock
        /// Wait until input that is being sent has finished.
        case takeInputLock
    }

    /// An agent may not cover the displays of a person who has taken control or is about to. The person's own
    /// shortcut always works. A paused handoff holds the input lock in this app, so waiting for it would leave the
    /// displays covered until control is returned from a menu bar that the curtain hides.
    static func step(agentRequest: Bool, isPaused: Bool, isChanging: Bool, holdsInputLock: Bool) -> Step {
        if agentRequest, isPaused || isChanging { return .abandon }
        return holdsInputLock ? .useHeldInputLock : .takeInputLock
    }

    static func acceptsAgentRequest(phase: CurtainPhase, sessionLocked: Bool, isPaused: Bool, isChanging: Bool,
                                    now: Date, deadline: Date) -> Bool {
        phase == .off && !sessionLocked && !isPaused && !isChanging && now < deadline
    }
}

struct CurtainPublication {
    let reading: CurtainReading
    let ownerPID: pid_t
    let ownerStartedAt: TimeInterval
    let coordinatorID: String

    var phase: CurtainPhase { reading.phase }
}

struct CurtainProcessIdentity: Equatable {
    let pid: pid_t
    let startedAt: TimeInterval?
}

enum CurtainPublicationOwnerDecision: Equatable {
    case noPublicationAndNoCoordinator
    case noPublicationWhileCoordinatorRuns
    case currentCoordinator
    case replacedCoordinatorWhileAppRuns
    case coordinatorExitedWhileOff
    case coordinatorExitedWhileCurtainMayBeOn

    static func evaluate(_ publication: CurtainPublication?, running: [CurtainProcessIdentity]) -> Self {
        guard let publication else {
            return running.isEmpty ? .noPublicationAndNoCoordinator : .noPublicationWhileCoordinatorRuns
        }
        guard running.count <= 1 else { return .replacedCoordinatorWhileAppRuns }
        if let current = running.first {
            guard current.pid == publication.ownerPID,
                  let startedAt = current.startedAt,
                  abs(startedAt - publication.ownerStartedAt) <= 0.01 else {
                return .replacedCoordinatorWhileAppRuns
            }
            return .currentCoordinator
        }
        return publication.reading.recorded == .off
            ? .coordinatorExitedWhileOff : .coordinatorExitedWhileCurtainMayBeOn
    }
}

// App and raw/packaged Helper processes share this app-neutral, per-user coordination directory. The
// Application Support owner marker is deliberately absent from this type: only MacControl.app owns it.
enum CurtainIPCStore {
    static let lifetimeSeconds: TimeInterval = 5
    private static let directoryName = "tw.com.eaman.MacControl.curtain"
    private static let publicationFileName = "status"
    private static let requestFileName = "enable-request"
    private static let maxFileBytes = 4096

    static func readPublication(at baseDirectory: URL? = nil, now: Date = Date()) throws -> CurtainPublication? {
        guard let directory = try verifiedDirectory(baseDirectory: baseDirectory, create: false) else { return nil }
        let file = directory.appendingPathComponent(publicationFileName, isDirectory: false)
        guard let data = try CurtainPrivateFile.read(file, maxBytes: maxFileBytes) else { return nil }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CurtainPrivateFile.error(EINVAL, path: file.path)
        }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count == 5,
              let phase = CurtainPhase(rawValue: String(lines[0])),
              let timestamp = Double(lines[1]), timestamp.isFinite,
              let pidValue = Int32(lines[2]), pidValue > 0,
              let ownerStartedAt = Double(lines[3]), ownerStartedAt.isFinite, ownerStartedAt > 0,
              let coordinatorID = validCoordinatorID(String(lines[4])) else {
            throw CurtainPrivateFile.error(EINVAL, path: file.path)
        }
        let age = now.timeIntervalSince1970 - timestamp
        guard age.isFinite else { throw CurtainPrivateFile.error(EINVAL, path: file.path) }
        let reading = CurtainReading(recorded: phase,
                                     stale: phase == .off ? false : abs(age) > CurtainStateStore.staleAfterSeconds)
        return CurtainPublication(reading: reading, ownerPID: pid_t(pidValue),
                                  ownerStartedAt: ownerStartedAt, coordinatorID: coordinatorID)
    }

    static func publish(_ phase: CurtainPhase, coordinatorID: String, ownerStartedAt: TimeInterval,
                        ownerPID: pid_t = getpid(),
                        at baseDirectory: URL? = nil, now: Date = Date()) throws {
        guard let coordinatorID = validCoordinatorID(coordinatorID) else {
            throw CurtainPrivateFile.error(EINVAL, path: "curtain coordinator ID")
        }
        let timestamp = now.timeIntervalSince1970
        guard timestamp.isFinite, ownerPID > 0, ownerStartedAt.isFinite, ownerStartedAt > 0 else {
            throw CurtainPrivateFile.error(EINVAL, path: "curtain publication")
        }
        guard let directory = try verifiedDirectory(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: "curtain IPC directory")
        }
        let file = directory.appendingPathComponent(publicationFileName, isDirectory: false)
        let text = "\(phase.rawValue)\n\(timestamp)\n\(ownerPID)\n\(ownerStartedAt)\n\(coordinatorID)\n"
        try CurtainPrivateFile.writeAtomically(Data(text.utf8), to: file)
    }

    @discardableResult
    static func writeEnableRequest(coordinatorID: String, at baseDirectory: URL? = nil,
                                   now: Date = Date()) throws -> Date {
        guard let coordinatorID = validCoordinatorID(coordinatorID) else {
            throw CurtainPrivateFile.error(EINVAL, path: "curtain coordinator ID")
        }
        let requestedAt = now.timeIntervalSince1970
        guard requestedAt.isFinite else { throw CurtainPrivateFile.error(EINVAL, path: "curtain request time") }
        guard let directory = try verifiedDirectory(baseDirectory: baseDirectory, create: false) else {
            throw CurtainPrivateFile.error(ENOENT, path: "curtain IPC directory")
        }
        let file = directory.appendingPathComponent(requestFileName, isDirectory: false)
        let text = "\(coordinatorID)\n\(requestedAt)\n"
        try CurtainPrivateFile.writeAtomically(Data(text.utf8), to: file)
        return Date(timeIntervalSince1970: requestedAt + lifetimeSeconds)
    }

    // Rename first so that each request can be consumed once, without deleting a newer atomic write.
    // The coordinator UUID prevents a request left by a previous app run from reactivating after restart.
    static func consumeEnableRequest(coordinatorID: String, at baseDirectory: URL? = nil,
                                     now: Date = Date()) throws -> Date? {
        guard let expectedID = validCoordinatorID(coordinatorID) else {
            throw CurtainPrivateFile.error(EINVAL, path: "curtain coordinator ID")
        }
        guard let directory = try verifiedDirectory(baseDirectory: baseDirectory, create: false) else { return nil }
        let source = directory.appendingPathComponent(requestFileName, isDirectory: false)
        let consumed = directory.appendingPathComponent(".consumed-\(UUID().uuidString)", isDirectory: false)
        guard rename(source.path, consumed.path) == 0 else {
            if errno == ENOENT { return nil }
            throw CurtainPrivateFile.error(errno, path: source.path)
        }
        defer { _ = unlink(consumed.path) }

        guard let data = try CurtainPrivateFile.read(consumed, maxBytes: maxFileBytes) else {
            throw CurtainPrivateFile.error(ENOENT, path: consumed.path)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CurtainPrivateFile.error(EINVAL, path: consumed.path)
        }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count == 2,
              let requestCoordinatorID = validCoordinatorID(String(lines[0])),
              let requestedAt = Double(lines[1]), requestedAt.isFinite else {
            return nil
        }
        let age = now.timeIntervalSince1970 - requestedAt
        guard requestCoordinatorID == expectedID, age.isFinite, age >= 0, age <= lifetimeSeconds else { return nil }
        return Date(timeIntervalSince1970: requestedAt + lifetimeSeconds)
    }

    static func directoryURL(baseDirectory: URL? = nil, create: Bool = false) throws -> URL? {
        try verifiedDirectory(baseDirectory: baseDirectory, create: create)
    }

    private static func validCoordinatorID(_ value: String) -> String? {
        UUID(uuidString: value)?.uuidString
    }

    private static func verifiedDirectory(baseDirectory: URL?, create: Bool) throws -> URL? {
        let root = try baseDirectory ?? darwinUserDirectory()
        try CurtainPrivateFile.verifyDirectory(root)
        let directory = root.appendingPathComponent(directoryName, isDirectory: true)
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            guard errno == ENOENT else { throw CurtainPrivateFile.error(errno, path: directory.path) }
            guard create else { return nil }
            guard mkdir(directory.path, mode_t(0o700)) == 0 || errno == EEXIST else {
                throw CurtainPrivateFile.error(errno, path: directory.path)
            }
            if lstat(directory.path, &info) != 0 {
                throw CurtainPrivateFile.error(errno, path: directory.path)
            }
        }
        try CurtainPrivateFile.verifyDirectory(directory, permissions: mode_t(0o700))
        return directory
    }

    #if MACCONTROL_TEST_STATE
    // The server that the protocol tests use never falls back to the person's own state. See TestStateBuild.swift.
    private static func darwinUserDirectory() throws -> URL {
        guard let value = ProcessInfo.processInfo.environment["MACCONTROL_TEST_STATE_DIRECTORY"], value.hasPrefix("/") else {
            throw CurtainPrivateFile.error(EINVAL, path: "MACCONTROL_TEST_STATE_DIRECTORY")
        }
        return URL(fileURLWithPath: value, isDirectory: true)
    }
    #else
    private static func darwinUserDirectory() throws -> URL {
        errno = 0
        let size = confstr(_CS_DARWIN_USER_DIR, nil, 0)
        guard size > 1, size <= 4096 else {
            throw CurtainPrivateFile.error(errno == 0 ? EINVAL : errno, path: "_CS_DARWIN_USER_DIR")
        }
        var buffer = [CChar](repeating: 0, count: Int(size))
        errno = 0
        let copied = confstr(_CS_DARWIN_USER_DIR, &buffer, buffer.count)
        guard copied > 1, copied <= size else {
            throw CurtainPrivateFile.error(errno == 0 ? EINVAL : errno, path: "_CS_DARWIN_USER_DIR")
        }
        let value = String(cString: buffer)
        guard value.hasPrefix("/"), !value.isEmpty else {
            throw CurtainPrivateFile.error(EINVAL, path: "_CS_DARWIN_USER_DIR")
        }
        return URL(fileURLWithPath: value, isDirectory: true)
    }
    #endif
}

enum CurtainPrivateFile {
    private static let owner = geteuid()

    static func error(_ code: Int32, path: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
    }

    static func verifyDirectory(_ url: URL, permissions: mode_t? = nil) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw error(errno, path: url.path)
        }
        guard info.st_uid == owner, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            throw error(EACCES, path: url.path)
        }
        if (info.st_mode & mode_t(0o022)) != 0 {
            throw error(EPERM, path: url.path)
        }
        if let permissions, (info.st_mode & mode_t(0o777)) != permissions {
            throw error(EPERM, path: url.path)
        }
    }

    static func ensurePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try verifyDirectory(url)
    }

    static func read(_ url: URL, maxBytes: Int = 4096) throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw error(errno, path: url.path)
        }
        defer { _ = close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw error(errno, path: url.path) }
        guard info.st_uid == owner,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (info.st_mode & mode_t(0o777)) == mode_t(0o600) else {
            throw error(EACCES, path: url.path)
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(1024, maxBytes + 1))
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            guard count >= 0 else {
                if errno == EINTR { continue }
                throw error(errno, path: url.path)
            }
            if count == 0 { break }
            guard data.count + count <= maxBytes else { throw error(EFBIG, path: url.path) }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    static func writeAtomically(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try verifyDirectory(directory)
        var existing = stat()
        if lstat(url.path, &existing) == 0 {
            guard existing.st_uid == owner,
                  (existing.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  (existing.st_mode & mode_t(0o777)) == mode_t(0o600) else {
                throw error(EACCES, path: url.path)
            }
        } else if errno != ENOENT {
            throw error(errno, path: url.path)
        }

        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString)",
                                                         isDirectory: false)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw error(errno, path: temporary.path) }
        var shouldRemoveTemporary = true
        defer { if shouldRemoveTemporary { _ = unlink(temporary.path) } }

        let writeResult = data.withUnsafeBytes { bytes -> Int32 in
            guard let base = bytes.baseAddress else { return 0 }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                guard written > 0 else { return EIO }
                offset += written
            }
            return 0
        }
        guard writeResult == 0 else {
            _ = close(descriptor)
            throw error(writeResult, path: temporary.path)
        }
        guard fchmod(descriptor, mode_t(0o600)) == 0, fsync(descriptor) == 0 else {
            let code = errno
            _ = close(descriptor)
            throw error(code, path: temporary.path)
        }
        guard close(descriptor) == 0 else { throw error(errno, path: temporary.path) }
        guard rename(temporary.path, url.path) == 0 else { throw error(errno, path: url.path) }
        shouldRemoveTemporary = false

        var published = stat()
        guard lstat(url.path, &published) == 0,
              published.st_uid == owner,
              (published.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (published.st_mode & mode_t(0o777)) == mode_t(0o600) else {
            throw error(errno == 0 ? EACCES : errno, path: url.path)
        }
    }
}

/// App-owned, per-user pause state shared with every MacControl helper. The epoch changes on both
/// handoff and resume so observations captured before either transition cannot authorize later input.
struct UserHandoffState: Equatable {
    let isPaused: Bool
    let epoch: UUID
    /// When a return from a conversation ends. A state read after that time is paused, so input also stops when
    /// MacControl.app is not running to save the new pause.
    var returnedUntil: Date?

    /// How long control stays returned from a conversation.
    static let returnLimit: TimeInterval = 30 * 60

    /// Whether the time is up. A time further away than the limit counts too: the clock was set back.
    /// Smaller changes are caught by MacControl.app's own clock while it runs.
    static func hasEnded(_ returnedUntil: Date, now: Date) -> Bool {
        let left = returnedUntil.timeIntervalSince(now)
        return !(left > 0 && left <= returnLimit + 5)
    }

    static let initial = UserHandoffState(
        isPaused: false,
        epoch: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    )
}

enum UserHandoffInputGate {
    static func blocksMutation(state: UserHandoffState) -> Bool { state.isPaused }

    /// Pointer and keyboard input that a stop ends partway, releasing what it holds down. Window moves, browser
    /// commands and pastes have their own steps to undo or confirm, so they finish and the pause waits for them.
    static func endsRunningInput(tool: String) -> Bool {
        ["mac_computer_use", "mac_mouse", "mac_scroll", "mac_type_text", "mac_key"].contains(tool)
    }

    static func blocksTermination(isPaused: Bool, isChanging: Bool, isAcknowledged: Bool) -> Bool {
        isChanging || (isPaused && !isAcknowledged)
    }

    static func requiresQuitConfirmation(isPaused: Bool, isChanging: Bool, isAcknowledged: Bool) -> Bool {
        isPaused && isAcknowledged && !isChanging
    }

    static func observationsMustBeInvalidated(previousEpoch: UUID?, currentEpoch: UUID) -> Bool {
        previousEpoch != currentEpoch
    }
}

enum AppTerminationDecision: Equatable {
    case allow
    case confirmPausedHandoff
    case cancel
}

enum AppTerminationPolicy {
    static func decision(curtainBlocks: Bool,
                         agentDisplayBlocks: Bool,
                         userHandoffBlocks: Bool,
                         userHandoffRequiresConfirmation: Bool) -> AppTerminationDecision {
        guard !curtainBlocks, !agentDisplayBlocks, !userHandoffBlocks else { return .cancel }
        return userHandoffRequiresConfirmation ? .confirmPausedHandoff : .allow
    }
}

enum UserHandoffObservationScope: Hashable {
    case screenshot
    case computerUseScreenshot
    case accessibility
    case browserTabs
    case browserSnapshot
    case windowList
    case agentDisplayList
    case menu
}

struct UserHandoffBrowserSnapshotKey: Hashable {
    let browser: String
    let tabID: Int
}

/// Tracks observations independently by input path. A screenshot must not refresh browser DOM refs,
/// and listing browser tabs must not refresh refs from an older DOM snapshot.
struct UserHandoffObservationHistory {
    private(set) var currentEpoch = UserHandoffState.initial.epoch
    private(set) var hasCrossedHandoffEpoch = false
    private var observedScopes: Set<UserHandoffObservationScope> = []
    private var observedBrowserSnapshots: Set<UserHandoffBrowserSnapshotKey> = []

    @discardableResult
    mutating func synchronize(to epoch: UUID) -> Bool {
        guard epoch != currentEpoch else { return false }
        currentEpoch = epoch
        hasCrossedHandoffEpoch = true
        observedScopes.removeAll()
        observedBrowserSnapshots.removeAll()
        return true
    }

    mutating func record(_ scope: UserHandoffObservationScope, at epoch: UUID) {
        guard epoch == currentEpoch, scope != .browserSnapshot else { return }
        observedScopes.insert(scope)
    }

    @discardableResult
    mutating func recordBrowserSnapshotResult(_ result: [String: Any], browser: String,
                                              requestedTabID: Int, at epoch: UUID) -> Bool {
        guard epoch == currentEpoch,
              let content = result["structuredContent"] as? [String: Any],
              content["connected"] as? Bool == true,
              content["user_action_required"] as? Bool == false,
              content["browser"] as? String == browser,
              let resultTabID = content["tab_id"] as? Int,
              resultTabID == requestedTabID,
              content["items"] as? [Any] != nil else { return false }
        observedBrowserSnapshots.insert(UserHandoffBrowserSnapshotKey(browser: browser, tabID: resultTabID))
        return true
    }

    func allowsMutation(state: UserHandoffState,
                        requiringAnyOf scopes: Set<UserHandoffObservationScope>,
                        browser: String? = nil, tabID: Int? = nil) -> Bool {
        guard !state.isPaused else { return false }
        guard hasCrossedHandoffEpoch, !scopes.isEmpty else { return true }
        let nonBrowserScopes = scopes.subtracting([.browserSnapshot])
        if !observedScopes.isDisjoint(with: nonBrowserScopes) { return true }
        guard scopes.contains(.browserSnapshot), let browser, let tabID else { return false }
        return observedBrowserSnapshots.contains(UserHandoffBrowserSnapshotKey(browser: browser, tabID: tabID))
    }
}

/// A small atomic state file in the same private, per-user IPC directory as the Screen Curtain.
/// Missing state means the feature has never been used. Corrupt or inaccessible state throws so
/// callers can fail closed instead of assuming that user input is allowed.
enum UserHandoffStateStore {
    private static let fileName = "user-handoff-state"
    private static let maximumFileBytes = 256

    static func read(at baseDirectory: URL? = nil, now: Date = Date()) throws -> UserHandoffState {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: false) else {
            return .initial
        }
        let file = directory.appendingPathComponent(fileName, isDirectory: false)
        guard let data = try CurtainPrivateFile.read(file, maxBytes: maximumFileBytes) else { return .initial }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CurtainPrivateFile.error(EINVAL, path: file.path)
        }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count == 3 || lines.count == 4, lines[0] == "1",
              let epoch = UUID(uuidString: String(lines[2])) else {
            throw CurtainPrivateFile.error(EINVAL, path: file.path)
        }
        let isPaused: Bool
        switch lines[1] {
        case "paused": isPaused = true
        case "resumed": isPaused = false
        default: throw CurtainPrivateFile.error(EINVAL, path: file.path)
        }
        guard lines.count == 4 else { return UserHandoffState(isPaused: isPaused, epoch: epoch) }
        guard !isPaused, lines[3].hasPrefix("until "), let seconds = Int64(lines[3].dropFirst(6)) else {
            throw CurtainPrivateFile.error(EINVAL, path: file.path)
        }
        let until = Date(timeIntervalSince1970: TimeInterval(seconds))
        return UserHandoffState(isPaused: UserHandoffState.hasEnded(until, now: now), epoch: epoch, returnedUntil: until)
    }

    static func write(_ state: UserHandoffState, at baseDirectory: URL? = nil) throws {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: "user handoff IPC directory")
        }
        let file = directory.appendingPathComponent(fileName, isDirectory: false)
        let phase = state.isPaused ? "paused" : "resumed"
        // A Helper from before this line existed cannot read the file, and refuses input until it is updated.
        let limit = state.isPaused ? "" : state.returnedUntil.map { "until \(Int64($0.timeIntervalSince1970))\n" } ?? ""
        let text = "1\n\(phase)\n\(state.epoch.uuidString.lowercased())\n\(limit)"
        try CurtainPrivateFile.writeAtomically(Data(text.utf8), to: file)
    }
}

enum AgentDisplayIPCAction: String, Codable {
    case list
    case movePrepare = "move_prepare"
    case moveConfirm = "move_confirm"
    case moveAbort = "move_abort"
    case restorePrepare = "restore_prepare"
    case restoreConfirm = "restore_confirm"
    case restoreAbort = "restore_abort"
    case restoreCancel = "restore_cancel"
}

struct AgentDisplayIPCRequest: Codable {
    let requestID: UUID
    let coordinatorID: String
    let issuedAt: Double
    let action: AgentDisplayIPCAction
    var recordID: UUID?
    var identity: AgentDisplayWindowIdentity?
    var sourceDisplayID: UInt32?
    var sourceDisplayUUID: String?
    var sourceDisplayBounds: AgentDisplayRect?
    var originalFrame: AgentDisplayRect?
    var currentFrame: AgentDisplayRect?
    var observedFrame: AgentDisplayRect?
    var localRecoveryConfirmed: Bool

    init(requestID: UUID = UUID(), coordinatorID: String, issuedAt: Double = Date().timeIntervalSince1970,
         action: AgentDisplayIPCAction, recordID: UUID? = nil,
         identity: AgentDisplayWindowIdentity? = nil, sourceDisplayID: UInt32? = nil,
         sourceDisplayUUID: String? = nil, sourceDisplayBounds: AgentDisplayRect? = nil,
         originalFrame: AgentDisplayRect? = nil, currentFrame: AgentDisplayRect? = nil,
         observedFrame: AgentDisplayRect? = nil, localRecoveryConfirmed: Bool = false) {
        self.requestID = requestID
        self.coordinatorID = coordinatorID
        self.issuedAt = issuedAt
        self.action = action
        self.recordID = recordID
        self.identity = identity
        self.sourceDisplayID = sourceDisplayID
        self.sourceDisplayUUID = sourceDisplayUUID
        self.sourceDisplayBounds = sourceDisplayBounds
        self.originalFrame = originalFrame
        self.currentFrame = currentFrame
        self.observedFrame = observedFrame
        self.localRecoveryConfirmed = localRecoveryConfirmed
    }

    var isWellFormed: Bool {
        guard UUID(uuidString: coordinatorID) != nil, issuedAt.isFinite else { return false }
        switch action {
        case .list:
            return recordID == nil && identity == nil && sourceDisplayID == nil
                && sourceDisplayUUID == nil && sourceDisplayBounds == nil
                && originalFrame == nil && currentFrame == nil && observedFrame == nil
                && !localRecoveryConfirmed
        case .movePrepare:
            guard let sourceDisplayID, sourceDisplayID != 0,
                  let sourceDisplayUUID, UUID(uuidString: sourceDisplayUUID) != nil,
                  let sourceDisplayBounds, sourceDisplayBounds.isValid,
                  let originalFrame, originalFrame.isValid else { return false }
            return recordID == nil && identity?.isValid == true
                && originalFrame.isContained(in: sourceDisplayBounds) && currentFrame == nil
                && observedFrame == nil && !localRecoveryConfirmed
        case .moveConfirm:
            return recordID != nil && identity?.isValid == true && observedFrame?.isValid == true
                && sourceDisplayID == nil && sourceDisplayUUID == nil && sourceDisplayBounds == nil
                && originalFrame == nil && currentFrame == nil
                && !localRecoveryConfirmed
        case .moveAbort:
            return recordID != nil && (identity == nil || identity?.isValid == true)
                && (observedFrame == nil || observedFrame?.isValid == true)
                && sourceDisplayID == nil && sourceDisplayUUID == nil && sourceDisplayBounds == nil
                && originalFrame == nil && currentFrame == nil
                && !localRecoveryConfirmed
        case .restorePrepare:
            return recordID != nil && identity?.isValid == true && currentFrame?.isValid == true
                && sourceDisplayID == nil && sourceDisplayUUID == nil && sourceDisplayBounds == nil
                && originalFrame == nil && observedFrame == nil
        case .restoreConfirm:
            return recordID != nil && identity?.isValid == true && observedFrame?.isValid == true
                && sourceDisplayID == nil && sourceDisplayUUID == nil && sourceDisplayBounds == nil
                && originalFrame == nil && currentFrame == nil
        case .restoreAbort:
            return recordID != nil && identity == nil && sourceDisplayID == nil
                && sourceDisplayUUID == nil && sourceDisplayBounds == nil && originalFrame == nil
                && currentFrame == nil && observedFrame == nil && !localRecoveryConfirmed
        case .restoreCancel:
            return recordID != nil && identity == nil && sourceDisplayID == nil
                && sourceDisplayUUID == nil && sourceDisplayBounds == nil && originalFrame == nil
                && currentFrame == nil && observedFrame == nil
        }
    }
}

struct AgentDisplayIPCResponse: Codable {
    let requestID: UUID
    let coordinatorID: String
    let issuedAt: Double
    let succeeded: Bool
    let errorCode: String?
    var enabled: Bool
    var record: AgentDisplayRestoreRecord?
    var records: [AgentDisplayRestoreRecord]
    var displayID: UInt32?
    var displayBounds: AgentDisplayRect?
    var targetFrame: AgentDisplayRect?

    init(requestID: UUID, coordinatorID: String, issuedAt: Double = Date().timeIntervalSince1970,
         succeeded: Bool, errorCode: String? = nil, enabled: Bool = false,
         record: AgentDisplayRestoreRecord? = nil, records: [AgentDisplayRestoreRecord] = [],
         displayID: UInt32? = nil, displayBounds: AgentDisplayRect? = nil,
         targetFrame: AgentDisplayRect? = nil) {
        self.requestID = requestID
        self.coordinatorID = coordinatorID
        self.issuedAt = issuedAt
        self.succeeded = succeeded
        self.errorCode = errorCode
        self.enabled = enabled
        self.record = record
        self.records = records
        self.displayID = displayID
        self.displayBounds = displayBounds
        self.targetFrame = targetFrame
    }

    var isWellFormed: Bool {
        guard UUID(uuidString: coordinatorID) != nil, issuedAt.isFinite,
              errorCode.map({ $0.count <= 64 && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } }) ?? true,
              records.count <= AgentDisplayPlacementState.maximumOutstandingRecords,
              records.allSatisfy(\.isWellFormed),
              record.map(\.isWellFormed) ?? true,
              displayID.map({ $0 != 0 }) ?? true,
              displayBounds.map(\.isValid) ?? true,
              targetFrame.map(\.isValid) ?? true else { return false }
        guard succeeded else {
            return errorCode != nil && record == nil && displayID == nil && targetFrame == nil
        }
        return errorCode == nil
    }
}

/// App-neutral, one-shot request/reply transport. Its private directory is also used by the Screen Curtain
/// coordinator; durable placement records live separately in MacControl.app's Application Support folder.
enum AgentDisplayIPCStore {
    static let requestLifetimeSeconds: TimeInterval = 30
    static let responseTimeoutSeconds: TimeInterval = 12
    static let maximumFileBytes = 32 * 1024
    private static let requestPrefix = "agent-display-request-"
    private static let responsePrefix = "agent-display-response-"
    private static let cancellationPrefix = "agent-display-cancel-"

    private struct CancellationMarker: Codable {
        let requestID: UUID
        let coordinatorID: String
        let issuedAt: Double
    }

    struct Interrupted: Error {
        let cancelled: Bool
        let requestWasClaimed: Bool
        let response: AgentDisplayIPCResponse?
    }

    static func writeRequest(_ request: AgentDisplayIPCRequest, at baseDirectory: URL? = nil) throws {
        guard request.isWellFormed else { throw CurtainPrivateFile.error(EINVAL, path: "agent display request") }
        let data = try JSONEncoder().encode(request)
        guard data.count <= maximumFileBytes else { throw CurtainPrivateFile.error(EFBIG, path: "agent display request") }
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: "agent display IPC directory")
        }
        let file = directory.appendingPathComponent(requestPrefix + request.requestID.uuidString.lowercased(),
                                                    isDirectory: false)
        try CurtainPrivateFile.writeAtomically(data, to: file)
    }

    /// Atomically claims each request before parsing it, so two app timer ticks cannot process the same move.
    static func consumeRequests(coordinatorID: String, at baseDirectory: URL? = nil,
                                now: Date = Date()) throws -> [AgentDisplayIPCRequest] {
        guard UUID(uuidString: coordinatorID) != nil else {
            throw CurtainPrivateFile.error(EINVAL, path: "agent display coordinator ID")
        }
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: false) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(requestPrefix) }.sorted()
        var requests: [AgentDisplayIPCRequest] = []
        for name in names.prefix(32) {
            let suffix = String(name.dropFirst(requestPrefix.count))
            guard let requestID = UUID(uuidString: suffix), requestID.uuidString.lowercased() == suffix else { continue }
            let source = directory.appendingPathComponent(name, isDirectory: false)
            let consumed = directory.appendingPathComponent(".consumed-agent-display-\(UUID().uuidString)",
                                                             isDirectory: false)
            guard rename(source.path, consumed.path) == 0 else {
                if errno == ENOENT { continue }
                throw CurtainPrivateFile.error(errno, path: source.path)
            }
            defer { _ = unlink(consumed.path) }
            guard let data = try CurtainPrivateFile.read(consumed, maxBytes: maximumFileBytes),
                  let request = try? JSONDecoder().decode(AgentDisplayIPCRequest.self, from: data),
                  request.requestID == requestID, request.coordinatorID == coordinatorID,
                  request.isWellFormed else { continue }
            let age = now.timeIntervalSince1970 - request.issuedAt
            guard age.isFinite, age >= 0, age <= requestLifetimeSeconds else { continue }
            requests.append(request)
        }
        return requests
    }

    static func writeResponse(_ response: AgentDisplayIPCResponse, at baseDirectory: URL? = nil) throws {
        guard response.isWellFormed else { throw CurtainPrivateFile.error(EINVAL, path: "agent display response") }
        let data = try JSONEncoder().encode(response)
        guard data.count <= maximumFileBytes else { throw CurtainPrivateFile.error(EFBIG, path: "agent display response") }
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: "agent display IPC directory")
        }
        let file = directory.appendingPathComponent(responsePrefix + response.requestID.uuidString.lowercased(),
                                                    isDirectory: false)
        try CurtainPrivateFile.writeAtomically(data, to: file)
    }

    static func readResponse(requestID: UUID, coordinatorID: String,
                             at baseDirectory: URL? = nil) throws -> AgentDisplayIPCResponse? {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: false) else { return nil }
        let file = directory.appendingPathComponent(responsePrefix + requestID.uuidString.lowercased(),
                                                    isDirectory: false)
        guard let data = try CurtainPrivateFile.read(file, maxBytes: maximumFileBytes) else { return nil }
        defer { _ = unlink(file.path) }
        guard let response = try? JSONDecoder().decode(AgentDisplayIPCResponse.self, from: data),
              response.requestID == requestID, response.coordinatorID == coordinatorID,
              response.isWellFormed else {
            throw CurtainPrivateFile.error(EINVAL, path: file.path)
        }
        return response
    }

    /// Withdraw a request if the app has not atomically claimed it, then leave a short-lived marker for the
    /// owner to check immediately before and after side-effecting request handling.
    @discardableResult
    static func withdraw(_ request: AgentDisplayIPCRequest, at baseDirectory: URL? = nil) throws -> Bool {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: "agent display IPC directory")
        }
        let marker = CancellationMarker(requestID: request.requestID,
                                       coordinatorID: request.coordinatorID,
                                       issuedAt: Date().timeIntervalSince1970)
        let markerData = try JSONEncoder().encode(marker)
        let markerURL = directory.appendingPathComponent(cancellationPrefix + request.requestID.uuidString.lowercased(),
                                                         isDirectory: false)
        var markerWriteFailure: Error?
        do { try CurtainPrivateFile.writeAtomically(markerData, to: markerURL) }
        catch { markerWriteFailure = error }
        let source = directory.appendingPathComponent(requestPrefix + request.requestID.uuidString.lowercased(),
                                                      isDirectory: false)
        let withdrawn = directory.appendingPathComponent(".withdrawn-agent-display-\(UUID().uuidString)",
                                                         isDirectory: false)
        guard rename(source.path, withdrawn.path) == 0 else {
            if errno == ENOENT { return true }
            if let markerWriteFailure { throw markerWriteFailure }
            throw CurtainPrivateFile.error(errno, path: source.path)
        }
        defer { _ = unlink(withdrawn.path) }
        guard let data = try CurtainPrivateFile.read(withdrawn, maxBytes: maximumFileBytes),
              let saved = try? JSONDecoder().decode(AgentDisplayIPCRequest.self, from: data),
              saved.requestID == request.requestID, saved.coordinatorID == request.coordinatorID else {
            try? clearCancellation(request.requestID, at: baseDirectory)
            return false
        }
        if markerWriteFailure == nil { try clearCancellation(request.requestID, at: baseDirectory) }
        return false
    }

    static func isCancelled(_ requestID: UUID, coordinatorID: String,
                            at baseDirectory: URL? = nil) throws -> Bool {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: false) else { return false }
        let file = directory.appendingPathComponent(cancellationPrefix + requestID.uuidString.lowercased(),
                                                    isDirectory: false)
        guard let data = try CurtainPrivateFile.read(file, maxBytes: 1024) else { return false }
        guard let marker = try? JSONDecoder().decode(CancellationMarker.self, from: data),
              marker.requestID == requestID, marker.coordinatorID == coordinatorID,
              marker.issuedAt.isFinite else { return false }
        return true
    }

    static func clearCancellation(_ requestID: UUID, at baseDirectory: URL? = nil) throws {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: false) else { return }
        let file = directory.appendingPathComponent(cancellationPrefix + requestID.uuidString.lowercased(),
                                                    isDirectory: false)
        guard unlink(file.path) == 0 || errno == ENOENT else {
            throw CurtainPrivateFile.error(errno, path: file.path)
        }
    }

    static func send(_ request: AgentDisplayIPCRequest, at baseDirectory: URL? = nil,
                     timeout: TimeInterval = responseTimeoutSeconds,
                     cancellationCheck: () throws -> Void = {}) throws -> AgentDisplayIPCResponse {
        guard timeout.isFinite, timeout > 0, timeout <= responseTimeoutSeconds else {
            throw CurtainPrivateFile.error(EINVAL, path: "agent display IPC timeout")
        }
        try writeRequest(request, at: baseDirectory)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(timeout * 1_000_000_000)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            do {
                try cancellationCheck()
            } catch {
                let claimed = (try? withdraw(request, at: baseDirectory)) ?? true
                let response = waitForResponse(request, at: baseDirectory, grace: 0.5)
                if response != nil { try? clearCancellation(request.requestID, at: baseDirectory) }
                throw Interrupted(cancelled: true, requestWasClaimed: claimed, response: response)
            }
            if let response = try readResponse(requestID: request.requestID,
                                               coordinatorID: request.coordinatorID,
                                               at: baseDirectory) { return response }
            usleep(50_000)
        }
        let claimed = (try? withdraw(request, at: baseDirectory)) ?? true
        let response = waitForResponse(request, at: baseDirectory, grace: 0.5)
        if response != nil { try? clearCancellation(request.requestID, at: baseDirectory) }
        throw Interrupted(cancelled: false, requestWasClaimed: claimed, response: response)
    }

    private static func waitForResponse(_ request: AgentDisplayIPCRequest,
                                        at baseDirectory: URL?, grace: TimeInterval) -> AgentDisplayIPCResponse? {
        let deadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(grace * 1_000_000_000)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let response = try? readResponse(requestID: request.requestID,
                                                coordinatorID: request.coordinatorID,
                                                at: baseDirectory) { return response }
            usleep(25_000)
        }
        return nil
    }
}

enum AgentDisplayPlacementArchive {
    static let maximumFileBytes = AgentDisplayIPCStore.maximumFileBytes

    static func load(from file: URL) throws -> AgentDisplayPlacementState? {
        guard let data = try CurtainPrivateFile.read(file, maxBytes: maximumFileBytes) else { return nil }
        return try JSONDecoder().decode(AgentDisplayPlacementState.self, from: data)
    }

    static func save(_ state: AgentDisplayPlacementState, to file: URL) throws {
        let directory = file.deletingLastPathComponent()
        try CurtainPrivateFile.ensurePrivateDirectory(directory)
        let data = try JSONEncoder().encode(state)
        guard data.count <= maximumFileBytes else { throw CurtainPrivateFile.error(EFBIG, path: file.path) }
        try CurtainPrivateFile.writeAtomically(data, to: file)
    }
}

// What the window server shows of MacControl.app's curtain panels on the displays in use.
enum CurtainCoverage: Equatable {
    case unknown
    case none
    case partial
    case full
}

// A status file alone cannot set coverage policy: an active curtain must be on every display, and an off
// status while curtain panels remain visible is a fault. While the session is locked, the app hides its
// panels behind the lock screen, and the checked status decides.
struct CurtainCheck: Equatable {
    let phase: CurtainPhase
    let problem: String?

    static func evaluate(_ reading: CurtainReading, sessionLocked: Bool, coverage: CurtainCoverage) -> CurtainCheck {
        if reading.stale && reading.recorded != .fault {
            return CurtainCheck(phase: .fault, problem: "MacControl.app has not confirmed the curtain for over \(Int(CurtainStateStore.staleAfterSeconds)) seconds, so the displays may be uncovered.")
        }
        if sessionLocked { return CurtainCheck(phase: reading.phase, problem: nil) }
        // The app shows its panels before it records active, and removes them before it records off.
        switch reading.phase {
        case .off where coverage == .unknown, .active where coverage == .unknown:
            return CurtainCheck(phase: .fault, problem: "The displays and windows could not be listed, so the curtain could not be checked.")
        case .off where coverage != .none:
            return CurtainCheck(phase: .fault, problem: "The curtain state says off, but curtain panels are still on the displays.")
        case .active where coverage != .full:
            return CurtainCheck(phase: .fault, problem: "The curtain state says active, but curtain panels do not cover every display.")
        default:
            return CurtainCheck(phase: reading.phase, problem: nil)
        }
    }
}

/// macOS lists new panels a moment after MacControl.app shows them and records active, so a mismatch seen while the
/// curtain is going up counts only once it lasts. A fault that the app itself recorded counts at once.
struct CurtainMismatchWait {
    static let seconds: TimeInterval = 1
    private var firstSeenAt: TimeInterval?

    mutating func shouldWait(_ check: CurtainCheck, at now: TimeInterval) -> Bool {
        guard check.phase == .fault, check.problem != nil else {
            firstSeenAt = nil
            return false
        }
        let first = firstSeenAt ?? now
        firstSeenAt = first
        return now - first < Self.seconds
    }
}

/// Escape held long enough at the Mac restores the displays. Times are seconds of system uptime.
struct EscapeHold {
    static let seconds: TimeInterval = 2
    /// A press whose release never arrived is forgotten after this long.
    static let longestSeconds: TimeInterval = 15
    private var pressedAt: TimeInterval?

    mutating func press(at now: TimeInterval) { if pressedAt == nil { pressedAt = now } }
    mutating func release() { pressedAt = nil }

    func isHeld(at now: TimeInterval) -> Bool { pressedAt.map { now - $0 < Self.longestSeconds } ?? false }
    func completes(at now: TimeInterval) -> Bool { isHeld(at: now) && pressedAt.map { now - $0 >= Self.seconds } == true }
}

// Whether keyboard or mouse input at the Mac, while the curtain is active, should lock it. Input counts once it is
// after the grace that ends at armedAt and has been seen for a moment, so the recovery shortcut, whose own key
// press is input too, can take the curtain down first; input close to that shortcut is let through.
enum LocalUseDecision: Equatable {
    case wait
    case ignoreShortcut
    case lock

    static let settleSeconds: TimeInterval = 0.3
    static let shortcutWindowSeconds: TimeInterval = 1

    static func decide(now: Date, armedAt: Date, inputAge: TimeInterval, lastShortcutAt: Date) -> LocalUseDecision {
        guard inputAge.isFinite, inputAge >= 0 else { return .wait }
        let inputAt = now.addingTimeInterval(-inputAge)
        guard inputAt > armedAt, inputAge >= settleSeconds else { return .wait }
        return abs(lastShortcutAt.timeIntervalSince(inputAt)) < shortcutWindowSeconds ? .ignoreShortcut : .lock
    }
}
