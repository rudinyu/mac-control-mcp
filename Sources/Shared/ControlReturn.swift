import AppKit
import Foundation
import Security

/// One step of ending a pause from a conversation. The Helper only passes the person's choices on: MacControl.app
/// makes the numbers, checks everything, and is the one that returns control.
struct ControlReturnRequest: Codable, Equatable {
    enum Step: Codable, Equatable {
        case begin
        /// The number the person chose, or nil when none matched.
        case choose(String?)
        case stop
    }

    /// The same for every step of one attempt.
    let id: UUID
    let turn: Int
    let process: ActivityProcess
    /// The pause the question is about. An answer never ends a later one.
    let epoch: UUID
    let sentAt: Date
    let step: Step

    static let expiresAfter: TimeInterval = 15

    func isCurrent(at now: Date) -> Bool {
        now.timeIntervalSince(sentAt) < Self.expiresAfter && sentAt.timeIntervalSince(now) < 5
    }
}

/// Numbers to choose from. Which one is right stays in MacControl.app.
struct ControlReturnChallenge: Codable, Equatable {
    let round: Int
    let options: [String]
}

struct ControlReturnReply: Codable, Equatable {
    enum Result: Codable, Equatable {
        case returned
        case challenge(ControlReturnChallenge)
        case problem(ControlReturnProblem)
    }

    let id: UUID
    let turn: Int
    let process: ActivityProcess
    let result: Result
}

/// Why control does not return from a conversation. The person can still return it at the Mac.
enum ControlReturnProblem: String, Codable {
    case turnedOff, pauseChanged, unconfirmed, macInUse, curtain, screenLocked, untrustedClient, olderHelper, failed
    case notSetUp, wrongNumber, expired, tooManyAttempts, busy
}

/// What both the Helper, before it asks, and MacControl.app, before it returns control, have to find.
struct ControlReturnConditions {
    var isTurnedOn: Bool
    var pause: UserHandoffState
    var askedEpoch: UUID
    var pauseIsConfirmed: Bool
    /// Seconds since the last use of the keyboard or mouse; not a number when unknown.
    var idleSeconds: TimeInterval
    var curtainIsOff: Bool
    var screenIsLocked: Bool
    var clientIsTrusted: Bool
    var hasOlderHelper: Bool

    /// Whoever used the Mac this recently can return control there, or may not want agents to continue.
    static let requiredIdleSeconds: TimeInterval = 60

    var problem: ControlReturnProblem? {
        if !isTurnedOn { return .turnedOff }
        if !pause.isPaused || pause.epoch != askedEpoch { return .pauseChanged }
        if !pauseIsConfirmed { return .unconfirmed }
        if !clientIsTrusted { return .untrustedClient }
        if !curtainIsOff { return .curtain }
        if screenIsLocked { return .screenLocked }
        if !(idleSeconds >= Self.requiredIdleSeconds) { return .macInUse }
        if hasOlderHelper { return .olderHelper }
        return nil
    }

    /// Also true when the session is not on the display, or cannot be read.
    static func screenIsLockedNow() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
            || (session["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue == false
    }

    static func currentIdleSeconds() -> TimeInterval {
        let types: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let ages = types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
        return ages.allSatisfy { $0 >= 0 } ? ages.min() ?? .nan : .nan
    }
}

/// How often one agent connection may ask about one pause, so it cannot wear the person down.
struct ControlReturnQuestions {
    static let maximum = 3
    private var epoch: UUID?
    private var count = 0
    private var wasDeclined = false

    mutating func mayAsk(about epoch: UUID) -> Bool {
        if self.epoch != epoch { self = ControlReturnQuestions(epoch: epoch) }
        return !wasDeclined && count < Self.maximum
    }

    mutating func noteAsked() { count += 1 }
    mutating func noteDeclined() { wasDeclined = true }

    init() {}
    private init(epoch: UUID) { self.epoch = epoch }
}

/// Recognises a client that is part of a signed app. A script that an agent starts could answer its own question, but
/// other programs, such as a shell, then stand between the app and the Helper, or hold the other end of its input or
/// output when the shell replaced itself with the Helper. This makes that hard, not impossible: another program by the
/// app's developer that runs an agent's code would still pass.
enum ControlReturnClient {
    static func isTrusted(_ helper: ActivityProcess) -> Bool {
        guard helper.isRunning else { return false }
        let chain = signedChain(from: helper.pid, parent: ActivityProcess.parent(of:), signature: signature(of:)) {
            NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular
        }
        guard let chain else { return false }
        let ends = Set(chain.flatMap { pid in openFiles(of: pid).compactMap { endpoint(pid, $0)?.own } })
        // Standard input and output, where the questions and answers travel.
        return [Int32(0), 1].allSatisfy { file in endpoint(helper.pid, file).map { ends.contains($0.peer) } ?? false }
            && helper.isRunning
    }

    private struct Endpoint: Hashable {
        let isSocket: Bool
        let handle: UInt64
    }

    /// Both ends of a pipe or local socket. nil for anything else, such as a file, a terminal, or a named pipe.
    private static func endpoint(_ pid: Int32, _ file: Int32) -> (own: Endpoint, peer: Endpoint)? {
        var pipe = pipe_fdinfo()
        let pipeSize = Int32(MemoryLayout<pipe_fdinfo>.size)
        if proc_pidfdinfo(pid, file, PROC_PIDFDPIPEINFO, &pipe, pipeSize) == pipeSize, pipe.pipeinfo.pipe_peerhandle != 0 {
            return (Endpoint(isSocket: false, handle: pipe.pipeinfo.pipe_handle), Endpoint(isSocket: false, handle: pipe.pipeinfo.pipe_peerhandle))
        }
        var socket = socket_fdinfo()
        let socketSize = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, file, PROC_PIDFDSOCKETINFO, &socket, socketSize) == socketSize,
              socket.psi.soi_kind == Int32(SOCKINFO_UN), socket.psi.soi_proto.pri_un.unsi_conn_so != 0 else { return nil }
        return (Endpoint(isSocket: true, handle: socket.psi.soi_so), Endpoint(isSocket: true, handle: socket.psi.soi_proto.pri_un.unsi_conn_so))
    }

    private static func openFiles(of pid: Int32) -> [Int32] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 32)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * stride))
        return files.prefix(max(0, Int(filled)) / stride)
            .filter { [UInt32(PROX_FDTYPE_PIPE), UInt32(PROX_FDTYPE_SOCKET)].contains($0.proc_fdtype) }.map(\.proc_fd)
    }

    struct Signature: Hashable {
        let team: String
        let program: String
    }

    /// The programs from the Helper's parent up to the app, or nil unless the same team signed them all. A program that
    /// is there twice was started again from inside the client, as an agent could do to answer for the person.
    static func signedChain(from helper: Int32, parent: (Int32) -> Int32?, signature: (Int32) -> Signature?, isApp: (Int32) -> Bool) -> [Int32]? {
        var chain: [Int32] = []
        var programs: Set<Signature> = []
        var next = parent(helper)
        for _ in 0..<32 {
            guard let pid = next, pid > 1, let current = signature(pid),
                  programs.first.map({ $0.team == current.team }) ?? true, programs.insert(current).inserted else { return nil }
            chain.append(pid)
            if isApp(pid) { return chain }
            next = parent(pid)
        }
        return nil
    }

    /// Whether a request comes from a Helper that the same developer signed as this app.
    static func isOwnHelper(_ process: ActivityProcess) -> Bool {
        guard process.isRunning, RunningHelpers.isHelper(process.pid), let own = signature(of: getpid())?.team else { return false }
        return signature(of: process.pid)?.team == own
    }

    /// Who signed a running program, or nil without a valid signature from Apple's developer program.
    static func signature(of pid: Int32) -> Signature? {
        var code: SecCode?, staticCode: SecStaticCode?, requirement: SecRequirement?, information: CFDictionary?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
        else { return nil }
        guard let details = information as? [String: Any], let team = details[kSecCodeInfoTeamIdentifier as String] as? String,
              let program = details[kSecCodeInfoIdentifier as String] as? String else { return nil }
        return Signature(team: team, program: program)
    }
}

/// Private per-user files next to the approvals, one per Helper.
enum ControlReturnStore {
    private static let requests = "control-return-requests"
    private static let replies = "control-return-replies"

    static func send(_ request: ControlReturnRequest, at baseDirectory: URL? = nil) throws {
        AppApprovalStore.remove(replies, for: request.process, at: baseDirectory)
        try AppApprovalStore.write(request, for: request.process, in: requests, at: baseDirectory)
    }

    static func withdraw(for process: ActivityProcess, at baseDirectory: URL? = nil) {
        AppApprovalStore.remove(requests, for: process, at: baseDirectory)
        AppApprovalStore.remove(replies, for: process, at: baseDirectory)
    }

    /// Takes every open request, so none is handled twice.
    static func takeRequests(at baseDirectory: URL? = nil, now: Date = Date()) -> [ControlReturnRequest] {
        let found = AppApprovalStore.entries(requests, baseDirectory) { (request: ControlReturnRequest) in request.process }
        found.forEach { AppApprovalStore.remove(requests, for: $0.process, at: baseDirectory) }
        return found.filter { $0.isCurrent(at: now) }
    }

    static func reply(_ reply: ControlReturnReply, at baseDirectory: URL? = nil) throws {
        try AppApprovalStore.write(reply, for: reply.process, in: replies, at: baseDirectory)
    }

    static func reply(to request: ControlReturnRequest, at baseDirectory: URL? = nil) -> ControlReturnReply? {
        AppApprovalStore.entries(replies, baseDirectory) { (reply: ControlReturnReply) in
            reply.id == request.id && reply.turn == request.turn && reply.process == request.process ? reply.process : nil
        }.first
    }
}
