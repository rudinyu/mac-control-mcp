import Foundation

// A lock shared by every mac-control server of this user. Each client starts its own server, so input from two
// clients could interleave, or one could restore the clipboard over the other's paste, and each server's check
// for a running recording sees only its own. The lock is an flock on a file in the user's temporary folder, so
// the system releases it when the server holding it ends, however it ends. Each SharedLock object is one holder.
// Its mutable descriptor is protected by guardLock, so one holder can safely unlock it from another task.
final class SharedLock: @unchecked Sendable {
    private let path: String
    private var descriptor: Int32 = -1
    private var access: SharedLockAccess?
    // The recording lock is released from the recording process's termination handler, on another thread.
    private let guardLock = NSLock()

    init(_ name: String) {
        path = Self.sharedFileURL("mac-control-\(name).lock").path
    }

    /// Stable per-user runtime storage shared by every helper, even when clients supply different TMPDIR values.
    static func sharedFileURL(_ fileName: String) -> URL {
        URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(fileName, isDirectory: false)
    }

    // The user's temporary folder as the system assigns it. A client can start its server with another TMPDIR,
    // which would put its lock files somewhere the other servers do not look.
    private static let folder: String = {
        #if MACCONTROL_TEST_STATE
        // MacControl.app holds the real input lock during a pause, and a test must neither wait for it nor take it.
        return ProcessInfo.processInfo.environment["MACCONTROL_TEST_STATE_DIRECTORY"] ?? "/var/empty"
        #else
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        return length > 0 && length <= buffer.count ? String(cString: buffer) : NSTemporaryDirectory()
        #endif
    }()

    var isHeld: Bool {
        guardLock.lock(); defer { guardLock.unlock() }
        return descriptor >= 0
    }

    // Takes the exclusive lock if no other server holds it. Throws only when the lock file cannot be used.
    func tryLock() throws -> Bool {
        try tryLock(access: .exclusive)
    }

    // Takes a shared lock that remains compatible with readers but blocks older exclusive Helpers.
    func trySharedLock() throws -> Bool {
        try tryLock(access: .shared)
    }

    private func tryLock(access requestedAccess: SharedLockAccess) throws -> Bool {
        guardLock.lock(); defer { guardLock.unlock() }
        if descriptor >= 0 {
            guard access == requestedAccess else {
                throw ToolFailure("A held shared lock cannot change between shared and exclusive access.", .internalError)
            }
            return true
        }
        // Temporary files can be cleaned up while a server runs. A lock on a deleted file excludes nobody who opens
        // the path afterwards, so it counts only if the path still names the locked file.
        for _ in 0..<Self.replacedFileAttempts {
            guard let opened = try openAndLock(requestedAccess) else { return false }
            if Self.isCurrentFile(opened, at: path) {
                descriptor = opened
                access = requestedAccess
                return true
            }
            close(opened)
        }
        return false
    }

    private static let replacedFileAttempts = 5

    private static func isCurrentFile(_ descriptor: Int32, at path: String) -> Bool {
        var locked = stat()
        var named = stat()
        return fstat(descriptor, &locked) == 0 && lstat(path, &named) == 0
            && locked.st_dev == named.st_dev && locked.st_ino == named.st_ino
    }

    // Returns nil only when another holder has the lock; any other failure is an error, not a busy lock.
    private func openAndLock(_ requestedAccess: SharedLockAccess) throws -> Int32? {
        let opened = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard opened >= 0 else {
            throw ToolFailure("Could not open \(path) to coordinate with other mac-control servers: \(String(cString: strerror(errno))).", .internalError)
        }
        // Another account could have made the file first; it must not be able to hold this user's lock.
        var info = stat()
        guard fstat(opened, &info) == 0, info.st_uid == getuid() else {
            close(opened)
            throw ToolFailure("\(path) belongs to another user, so mac-control cannot coordinate with your other servers. Remove it and try again.", .setup)
        }
        while flock(opened, requestedAccess.flockOperation | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(opened)
            if code == EWOULDBLOCK { return nil }
            throw ToolFailure("Could not lock \(path) to coordinate with other mac-control servers: \(String(cString: strerror(code))).", .internalError)
        }
        return opened
    }

    // Waits up to timeout for the exclusive lock, checking for cancellation. stopWaiting is asked only while
    // another holder has the lock, and ends the wait early when it returns true.
    func lock(timeout: TimeInterval, cancellation: Cancellation,
              stopWaiting: () -> Bool = { false }) throws -> Bool {
        try lock(timeout: timeout, cancellation: cancellation, access: .exclusive, stopWaiting: stopWaiting)
    }

    // Waits up to timeout for shared access, checking for cancellation.
    func lockShared(timeout: TimeInterval, cancellation: Cancellation,
                    stopWaiting: () -> Bool = { false }) throws -> Bool {
        try lock(timeout: timeout, cancellation: cancellation, access: .shared, stopWaiting: stopWaiting)
    }

    private func lock(timeout: TimeInterval, cancellation: Cancellation,
                      access requestedAccess: SharedLockAccess, stopWaiting: () -> Bool) throws -> Bool {
        // Uptime, so a clock change can neither extend nor cut short the wait.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if try tryLock(access: requestedAccess) { return true }
            try cancellation.check()
            if stopWaiting() || ProcessInfo.processInfo.systemUptime >= deadline { return false }
            usleep(50_000)
        }
    }

    func unlock() {
        guardLock.lock(); defer { guardLock.unlock() }
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
        access = nil
    }
}

private enum SharedLockAccess: Equatable {
    case shared
    case exclusive

    var flockOperation: Int32 {
        switch self {
        case .shared: return LOCK_SH
        case .exclusive: return LOCK_EX
        }
    }
}
