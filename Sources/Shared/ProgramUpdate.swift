import Darwin
import Foundation
import Security

// Lets a running server become the new version of itself when its program file is replaced, so the client that
// started it need not be restarted. exec keeps the process and its standard input and output, so the client's
// connection goes on as it was.
final class ProgramUpdate {
    private struct FileID: Equatable {
        let device: dev_t, inode: ino_t, size: off_t, seconds: Int, nanoseconds: Int
    }

    // What the new version needs from the old one, in the environment, and removed from it as soon as it is read.
    private static let handoffVariable = "MACCONTROL_UPDATE_HANDOFF"
    // How long the file must stay the same before it is used, since a copy or a build may still be writing it.
    private static let settleSeconds: TimeInterval = 2
    private static let trialSeconds: TimeInterval = 10

    private let path: String
    private let running: FileID?
    // What the new file's signature must satisfy: this program's own identity when it is signed by a team. A
    // local build has no lasting identity to hold the next one to.
    private let requirement: SecRequirement?
    private let signedByTeam: Bool
    // Guards what follows: a new file is checked in the background, so requests are answered meanwhile.
    private let state = NSLock()
    private var checking = false
    // The file that passed, which is not checked again while the server waits for a moment to switch.
    private var verified: FileID?
    private var candidate: FileID?
    private var candidateSince = Date()
    // A file that could not be used is tried again later: the app around it may still have been copying.
    private let retrySeconds: TimeInterval = 15
    private var refused: FileID?
    private var refusedAt = Date()

    init() {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        var size = UInt32(buffer.count)
        let found = _NSGetExecutablePath(&buffer, &size) == 0 ? String(cString: buffer) : ""
        path = realpath(found, nil).map { resolved in
            defer { free(resolved) }
            return String(cString: resolved)
        } ?? found
        running = Self.fileID(path)
        (requirement, signedByTeam) = Self.ownSignature()
    }

    // Whether another program file has taken this one's place and is safe to run. Returns at once; a file not yet
    // checked is checked in the background, for a later call to report.
    func isReady() -> Bool {
        state.lock(); defer { state.unlock() }
        guard let running, let found = Self.fileID(path), found != running else {
            candidate = nil
            return false
        }
        if found == verified { return true }
        if checking { return false }
        if found == refused, Date().timeIntervalSince(refusedAt) < retrySeconds { return false }
        if found != candidate {
            candidate = found
            candidateSince = Date()
            return false
        }
        guard Date().timeIntervalSince(candidateSince) >= Self.settleSeconds else { return false }
        checking = true
        Thread { [self] in check(found) }.start()
        return false
    }

    private func check(_ file: FileID) {
        let passed = signatureIsAcceptable() && startsAndEnds() && Self.fileID(path) == file
        state.lock(); defer { state.unlock() }
        checking = false
        if passed {
            verified = file
            return
        }
        if refused != file { log("The new version at \(path) cannot be used yet, so this one keeps running.") }
        refuse(file)
    }

    // Becomes the new version. Returns only if that failed. No other thread may be using standard input or output.
    func replaceProcess(handoff: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: handoff),
              let text = String(data: data, encoding: .utf8) else { return }
        state.lock(); defer { state.unlock() }
        guard let verified, Self.fileID(path) == verified else { return }
        // The new version opens what it needs; only the standard streams are kept.
        for descriptor in 3..<min(max(3, getdtablesize()), 10_240) {
            let flags = fcntl(descriptor, F_GETFD)
            if flags >= 0 { _ = fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) }
        }
        setenv(Self.handoffVariable, text, 1)
        var arguments: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) }
        arguments.append(nil)
        execv(path, &arguments)
        let reason = String(cString: strerror(errno))
        arguments.forEach { free($0) }
        unsetenv(Self.handoffVariable)
        refuse(verified)
        log("Could not start the new version at \(path): \(reason).")
    }

    private func refuse(_ file: FileID) {
        verified = nil
        refused = file
        refusedAt = Date()
    }

    // What the previous version handed over, or nil when the client started this process.
    static func takeHandoff() -> [String: Any]? {
        guard let value = getenv(handoffVariable) else { return nil }
        let text = String(cString: value)
        unsetenv(handoffVariable)
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    private static func fileID(_ path: String) -> FileID? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileID(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                      seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    // Read at the start, while the file on disk is still this program's.
    private static func ownSignature() -> (SecRequirement?, Bool) {
        var code: SecCode?, staticCode: SecStaticCode?, information: CFDictionary?, requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] != nil else { return (nil, false) }
        SecCodeCopyDesignatedRequirement(staticCode, [], &requirement)
        return (requirement, true)
    }

    // A half-copied app fails this too, since its files do not match its signature yet.
    private func signatureIsAcceptable() -> Bool {
        if signedByTeam && requirement == nil { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let result = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement)
        // Local builds for Intel are not signed at all.
        return result == errSecSuccess || (!signedByTeam && result == errSecCSUnsigned)
    }

    // Runs the new version with no input, which makes a server end at once with status 0. A program that cannot
    // load fails here, in a process of its own, instead of ending the client's connection.
    private func startsAndEnds() -> Bool {
        let trial = Process()
        trial.executableURL = URL(fileURLWithPath: path)
        trial.arguments = Array(CommandLine.arguments.dropFirst())
        trial.standardInput = FileHandle.nullDevice
        trial.standardOutput = FileHandle.nullDevice
        trial.standardError = FileHandle.nullDevice
        guard (try? trial.run()) != nil else { return false }
        let deadline = Date().addingTimeInterval(Self.trialSeconds)
        while trial.isRunning {
            if Date() >= deadline {
                kill(trial.processIdentifier, SIGKILL)
                return false
            }
            usleep(20_000)
        }
        return trial.terminationReason == .exit && trial.terminationStatus == 0
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
