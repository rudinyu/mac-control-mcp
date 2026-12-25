import Darwin
import Foundation

/// The security record of which apps agents read or operated, and whether they did it in the background. A Helper
/// writes a line before it touches anything and refuses the call when it cannot, so no use goes unrecorded.
/// It names the agent, tool, and app only: never text, titles, coordinates, or what the person did.
struct AgentActivityEntry: Codable, Equatable {
    enum Event: String, Codable { case started, done, failed, gaveWay = "gave_way_to_user", mustObserveAgain = "must_observe_again" }
    enum Kind: String, Codable { case read, operate }
    enum Mode: String, Codable { case background, desktop }

    let time: Date
    /// Joins the line written before a call to the one with its result.
    let id: UUID
    let event: Event
    let kind: Kind
    let mode: Mode
    let tool: String
    var action: String?
    /// nil when the call covers the whole desktop or the app could not be identified.
    var bundleID: String?
    var appName: String?
    var appPID: Int32?
    let client: String
    let helperPID: Int32
    var desktopReason: String?
    var error: String?
    var waitSeconds: Int?
}

enum AgentActivityLog {
    static let maximumBytes = 5_000_000
    static let archivedFiles = 4

    /// A Helper built from source writes its own file, so tests and development do not mix with real use.
    static func url(development: Bool) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Logs/MacControl/agent-activity\(development ? "-development" : "").log", isDirectory: false)
    }

    static func append(_ entry: AgentActivityEntry, to url: URL, maximumBytes: Int = maximumBytes) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(entry)
        data.append(0x0A)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A second Helper may replace a full file between opening and locking it; then the new file is opened.
        for _ in 0..<5 {
            let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw failure(errno, url) }
            defer { close(descriptor) }
            while flock(descriptor, LOCK_EX) != 0 { guard errno == EINTR else { throw failure(errno, url) } }
            var info = stat(), current = stat()
            guard fstat(descriptor, &info) == 0 else { throw failure(errno, url) }
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid() else { throw failure(EACCES, url) }
            guard lstat(url.path, &current) == 0, current.st_ino == info.st_ino else { continue }
            if info.st_size > 0, info.st_size + off_t(data.count) > off_t(maximumBytes) {
                for index in stride(from: archivedFiles - 1, through: 1, by: -1) {
                    _ = rename(archive(url, index).path, archive(url, index + 1).path)
                }
                guard rename(url.path, archive(url, 1).path) == 0 else { throw failure(errno, url) }
                continue
            }
            let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            guard written == data.count else {
                let code = written < 0 ? errno : EIO
                _ = ftruncate(descriptor, info.st_size)
                throw failure(code, url)
            }
            return
        }
        throw failure(EBUSY, url)
    }

    static func archive(_ url: URL, _ index: Int) -> URL { URL(fileURLWithPath: url.path + ".\(index)") }

    private static func failure(_ code: Int32, _ url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
    }

    struct Reading {
        var entries: [AgentActivityEntry] = []
        /// Lines that could not be read, which the viewer reports instead of hiding.
        var unreadableLines = 0
    }

    /// Every kept entry, oldest first. Throws when a file exists but cannot be read.
    static func read(from url: URL) throws -> Reading {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var reading = Reading()
        for file in (1...archivedFiles).reversed().map({ archive(url, $0) }) + [url] {
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            for line in try Data(contentsOf: file).split(separator: 0x0A) {
                if let entry = try? decoder.decode(AgentActivityEntry.self, from: line) { reading.entries.append(entry) } else { reading.unreadableLines += 1 }
            }
        }
        return reading
    }
}

/// How agents used one app, for the viewer.
struct AgentAppUseSummary: Identifiable, Equatable {
    /// A question to the user that touches no app. Shown apart, so it does not look like use of the whole desktop.
    static let controlReturnTool = "mac_request_control_return"
    /// The line break keeps the row apart from an app that has the tool's name.
    static let controlReturnID = "\n" + controlReturnTool

    /// A bundle ID, a name for an app without one, `controlReturnID`, or empty for calls on the whole desktop.
    let id: String
    var name: String
    var lastUsed: Date
    var backgroundActions = 0
    var desktopActions = 0
    var reads = 0
    var clients: Set<String> = []

    static func summaries(_ entries: [AgentActivityEntry]) -> [AgentAppUseSummary] {
        var found: [String: AgentAppUseSummary] = [:]
        // The line written before each call counts it; a refused call touched nothing.
        for entry in entries where entry.event == .started {
            let id = entry.bundleID ?? entry.appName ?? (entry.tool == controlReturnTool ? controlReturnID : "")
            var summary = found[id] ?? AgentAppUseSummary(id: id, name: entry.appName ?? id, lastUsed: entry.time)
            if let name = entry.appName { summary.name = name }
            summary.lastUsed = max(summary.lastUsed, entry.time)
            switch (entry.kind, entry.mode) {
            case (.read, _): summary.reads += 1
            case (.operate, .background): summary.backgroundActions += 1
            case (.operate, .desktop): summary.desktopActions += 1
            }
            summary.clients.insert(entry.client)
            found[id] = summary
        }
        return found.values.sorted { ($0.lastUsed, $1.id) > ($1.lastUsed, $0.id) }
    }
}
