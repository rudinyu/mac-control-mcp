import Darwin
import Foundation

enum BrowserNativeWireError: Error {
    case timedOut
}

// Private per-user socket and length-prefixed JSON frames shared by MacControl and the browser native host.
enum BrowserNativeWire {
    static let maximumMessageBytes = 1_000_000
    static let safariAppGroup = "group.tw.com.eaman.MacControlBrowser"
    static let activeOwnerErrorCode = 3
    static let socketPathEnvironmentVariable = "MACCONTROL_BROWSER_BRIDGE_SOCKET_PATH"
    private static let proxyBrowsers: Set<String> = ["chrome", "firefox", "safari"]
    private static let invalidSocketPathErrorCode = 18

    static var socketPath: String {
        guard let override = getenv(socketPathEnvironmentVariable) else { return defaultSocketPath }
        return String(cString: override)
    }

    static var safariSocketPath: String? {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: safariAppGroup) else { return nil }
        // sockaddr_un.sun_path is short on macOS; use a private child in the shared container rather than a
        // long descriptive path. The group container itself is left untouched.
        return container.appendingPathComponent("b", isDirectory: true).appendingPathComponent("s").path
    }

    static func prepareSocketDirectory(for path: String) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var info = stat()
        guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), (info.st_mode & 0o077) == 0 else {
            throw NSError(domain: "MacControlBrowser", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The browser bridge directory is not private to this Mac user."])
        }
    }

    static func connect() throws -> Int32 {
        let path = try configuredSocketPath()
        try validateOverrideDirectory(at: path)
        return try connect(to: path)
    }

    static func connect(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError("create browser socket") }
        var address = try addressForSocket(path)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = posixError("connect to MacControl browser bridge")
            close(fd)
            throw error
        }
        return fd
    }

    static func bindAndListen() throws -> Int32 {
        let path = try configuredSocketPath()
        try validateOverrideDirectory(at: path)
        return try bindAndListen(at: path)
    }

    static func bindAndListen(at path: String) throws -> Int32 {
        try prepareSocketDirectory(for: path)
        let initializationLock = try acquireInitializationLock(for: path)
        defer {
            _ = flock(initializationLock, LOCK_UN)
            close(initializationLock)
        }
        try removeStaleSocketIfPresent(at: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError("create browser listener") }
        var address = try addressForSocket(path)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = posixError("start browser bridge listener")
            close(fd)
            throw error
        }
        var boundSocket = stat()
        guard lstat(path, &boundSocket) == 0, (boundSocket.st_mode & S_IFMT) == S_IFSOCK,
              boundSocket.st_uid == getuid() else {
            close(fd)
            throw NSError(domain: "MacControlBrowser", code: 17,
                          userInfo: [NSLocalizedDescriptionKey: "The browser bridge socket changed during setup."])
        }
        guard chmod(path, 0o600) == 0 else {
            let error = posixError("start browser bridge listener")
            close(fd)
            unlinkSocketIfSame(at: path, as: boundSocket)
            throw error
        }
        guard listen(fd, 8) == 0 else {
            let error = posixError("start browser bridge listener")
            close(fd)
            unlinkSocketIfSame(at: path, as: boundSocket)
            throw error
        }
        return fd
    }

    static func send(_ object: [String: Any], to fd: Int32, beforeWrite: (() throws -> Void)? = nil) throws {
        guard JSONSerialization.isValidJSONObject(object),
              let body = try? JSONSerialization.data(withJSONObject: object),
              body.count <= maximumMessageBytes else {
            throw NSError(domain: "MacControlBrowser", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "Browser bridge message is invalid or too large."])
        }
        var length = UInt32(body.count).littleEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(body)
        try writeAll(fd, frame, beforeWrite: beforeWrite)
    }

    static func receive(from fd: Int32, cancellation: Cancellation? = nil,
                        timeout: TimeInterval? = nil) throws -> [String: Any] {
        let deadline = timeout.map { Date(timeIntervalSinceNow: max(0.001, $0)) }
        let header = try readExactly(fd, count: 4, cancellation: cancellation, deadline: deadline)
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        guard length > 0, length <= maximumMessageBytes else {
            throw NSError(domain: "MacControlBrowser", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "Browser bridge frame length is invalid."])
        }
        let body = try readExactly(fd, count: Int(length), cancellation: cancellation, deadline: deadline)
        guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw NSError(domain: "MacControlBrowser", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "Browser bridge frame is not a JSON object."])
        }
        return object
    }

    // A secondary MCP server uses the primary bridge's private per-user socket. Each call has its own framed
    // connection, so request IDs are checked independently and cancelling a client can close only that request.
    static func proxyRequest(browser: String, payload: [String: Any], cancellation: Cancellation?,
                             socketPath: String? = nil, requestStarted: (() -> Void)? = nil,
                             timeout: TimeInterval? = nil) throws -> [String: Any] {
        try cancellation?.check()
        let targetSocketPath: String
        if let socketPath {
            targetSocketPath = socketPath
        } else {
            targetSocketPath = try configuredSocketPath()
            try validateOverrideDirectory(at: targetSocketPath)
        }
        let descriptor = try connect(to: targetSocketPath)
        defer {
            _ = shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
        }
        let requestID = UUID().uuidString
        try send(["type": "proxy_request", "request_id": requestID, "browser": browser, "payload": payload],
                 to: descriptor, beforeWrite: { try cancellation?.check() })
        requestStarted?()
        let response = try receive(from: descriptor, cancellation: cancellation, timeout: timeout)
        guard response["type"] as? String == "proxy_response",
              response["request_id"] as? String == requestID,
              let result = response["result"] as? [String: Any] else {
            throw NSError(domain: "MacControlBrowser", code: 14,
                          userInfo: [NSLocalizedDescriptionKey: "The active browser bridge returned an invalid proxy response."])
        }
        return result
    }

    // The primary owner accepts one framed proxy request per connection. Closing that connection cancels only
    // its in-flight browser request; the owner's native-host and Safari sockets remain owned by this process.
    static func serveProxyRequest(on descriptor: Int32, message firstMessage: [String: Any]? = nil,
                                  handler: (String, [String: Any], Cancellation) throws -> [String: Any]) throws {
        let message: [String: Any]
        if let firstMessage { message = firstMessage }
        else { message = try receive(from: descriptor) }
        guard message["type"] as? String == "proxy_request",
              let requestID = message["request_id"] as? String,
              let browser = message["browser"] as? String, proxyBrowsers.contains(browser),
              let payload = message["payload"] as? [String: Any] else {
            throw NSError(domain: "MacControlBrowser", code: 15,
                          userInfo: [NSLocalizedDescriptionKey: "The secondary browser bridge request is invalid."])
        }
        let cancellation = Cancellation()
        let watcherStop = DispatchSemaphore(value: 0)
        let watcherDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            defer { watcherDone.signal() }
            while watcherStop.wait(timeout: .now()) == .timedOut {
                var state = pollfd(fd: descriptor,
                                   events: Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL), revents: 0)
                let result = poll(&state, 1, 50)
                if result > 0 && (state.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    cancellation.cancel()
                    return
                }
                if result > 0 && (state.revents & Int16(POLLIN)) != 0 {
                    var byte: UInt8 = 0
                    let peeked = Darwin.recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
                    if peeked == 0 || peeked > 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                        cancellation.cancel()
                        return
                    }
                }
                if result < 0 && errno != EINTR {
                    cancellation.cancel()
                    return
                }
            }
        }
        defer {
            watcherStop.signal()
            watcherDone.wait()
        }
        do {
            let result = try handler(browser, payload, cancellation)
            try cancellation.check()
            try send(["type": "proxy_response", "request_id": requestID, "result": result], to: descriptor)
        } catch is CancelledError {
            throw CancelledError()
        } catch {
            let result: [String: Any] = ["browser": browser, "source": "\(browser)-web-extension", "connected": false,
                                         "user_action_required": true, "message": error.localizedDescription]
            try send(["type": "proxy_response", "request_id": requestID, "result": result], to: descriptor)
        }
    }

    static func isActiveOwnerError(_ error: Error) -> Bool {
        let value = error as NSError
        return value.domain == "MacControlBrowser" && value.code == activeOwnerErrorCode
    }

    static func activeOwnerAfterBindError(_ error: Error, at path: String) -> Bool {
        if isActiveOwnerError(error) { return true }
        let value = error as NSError
        guard value.domain == NSPOSIXErrorDomain && value.code == Int(EADDRINUSE) else { return false }
        return (try? activeOwnerExists(at: path)) ?? false
    }

    private static func addressForSocket(_ path: String) throws -> sockaddr_un {
        let pathBytes = Array(path.utf8CString)
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count <= capacity else {
            throw NSError(domain: "MacControlBrowser", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "The browser bridge socket path is too long."])
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            for index in pathBytes.indices { destination[index] = UInt8(bitPattern: pathBytes[index]) }
        }
        return address
    }

    private static var defaultSocketPath: String {
        cachesDirectory.appendingPathComponent("MacControl/BrowserBridge/native.sock").path
    }

    private static func configuredSocketPath() throws -> String {
        guard let override = getenv(socketPathEnvironmentVariable) else { return defaultSocketPath }
        guard let path = String(validatingUTF8: override), !path.isEmpty, path.hasPrefix("/"), path != "/" else {
            throw invalidSocketPathError("The browser bridge socket override must be a non-empty absolute path.")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw invalidSocketPathError("The browser bridge socket override contains an invalid path component.")
        }
        let address = sockaddr_un()
        guard path.utf8CString.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw invalidSocketPathError("The browser bridge socket override is too long.")
        }
        return path
    }

    private static func validateOverrideDirectory(at path: String) throws {
        guard getenv(socketPathEnvironmentVariable) != nil else { return }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT {
                throw invalidSocketPathError("The browser bridge socket override directory must already exist and be private to this Mac user.")
            }
            throw posixError("inspect browser bridge socket override directory")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
              (info.st_mode & 0o777) == 0o700 else {
            throw invalidSocketPathError("The browser bridge socket override must use an existing 0700 directory owned by this Mac user.")
        }
    }

    private static func invalidSocketPathError(_ message: String) -> NSError {
        NSError(domain: "MacControlBrowser", code: invalidSocketPathErrorCode,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func removeStaleSocketIfPresent(at path: String) throws {
        for _ in 0..<3 {
            var existing = stat()
            if lstat(path, &existing) != 0 {
                if errno == ENOENT { return }
                throw posixError("inspect browser bridge socket")
            }
            guard (existing.st_mode & S_IFMT) == S_IFSOCK, existing.st_uid == getuid() else {
                throw NSError(domain: "MacControlBrowser", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "A non-owned file blocks the browser bridge socket."])
            }
            if try activeOwnerExists(at: path) { throw activeOwnerError() }

            // A competing process may have replaced a stale socket while it was being probed. Only unlink the
            // same socket inode inspected above; if it changed, probe the new entry instead.
            var current = stat()
            if lstat(path, &current) != 0 {
                if errno == ENOENT { return }
                throw posixError("recheck browser bridge socket")
            }
            guard current.st_dev == existing.st_dev && current.st_ino == existing.st_ino else { continue }
            if unlink(path) == 0 { return }
            if errno == ENOENT { return }
            throw posixError("remove stale browser socket")
        }
        throw NSError(domain: "MacControlBrowser", code: activeOwnerErrorCode,
                      userInfo: [NSLocalizedDescriptionKey: "The browser bridge socket changed while another owner was starting."])
    }

    private static func unlinkSocketIfSame(at path: String, as expected: stat) {
        var current = stat()
        guard lstat(path, &current) == 0, current.st_dev == expected.st_dev,
              current.st_ino == expected.st_ino else { return }
        _ = unlink(path)
    }

    private static func acquireInitializationLock(for socketPath: String) throws -> Int32 {
        let path = socketPath + ".initlock"
        let descriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw posixError("open browser bridge initialization lock") }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let error = posixError("inspect browser bridge initialization lock")
            close(descriptor)
            throw error
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), (info.st_mode & 0o077) == 0 else {
            close(descriptor)
            throw NSError(domain: "MacControlBrowser", code: 16,
                          userInfo: [NSLocalizedDescriptionKey: "The browser bridge initialization lock is not private to this Mac user."])
        }
        guard flock(descriptor, LOCK_EX) == 0 else {
            let error = posixError("lock browser bridge initialization")
            close(descriptor)
            throw error
        }
        return descriptor
    }

    private static func activeOwnerExists(at path: String) throws -> Bool {
        for attempt in 0..<3 {
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            guard probe >= 0 else { throw posixError("probe browser bridge owner") }
            var address = try addressForSocket(path)
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            let connectionError = errno
            close(probe)
            if connected == 0 { return true }
            if connectionError == EAGAIN || connectionError == EWOULDBLOCK { return true }
            if connectionError != ECONNREFUSED { return false }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.025) }
        }
        return false
    }

    private static func activeOwnerError() -> NSError {
        NSError(domain: "MacControlBrowser", code: activeOwnerErrorCode,
                userInfo: [NSLocalizedDescriptionKey: "Another MacControl browser bridge is already running."])
    }

    private static var cachesDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ??
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
    }

    private static func writeAll(_ fd: Int32, _ data: Data, beforeWrite: (() throws -> Void)? = nil) throws {
        // A peer can cancel and close between a cancellation check and this write. Keep that race local to this
        // request instead of allowing SIGPIPE to terminate the primary browser bridge owner. Native Messaging
        // also uses this framing on stdout pipes, which require write rather than send.
        var socketType: Int32 = 0
        var socketTypeSize = socklen_t(MemoryLayout<Int32>.size)
        let isSocket = getsockopt(fd, SOL_SOCKET, SO_TYPE, &socketType, &socketTypeSize) == 0
        if isSocket {
            var noSignal: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            try beforeWrite?()
            while sent < raw.count {
                let count = isSocket
                    ? Darwin.send(fd, base.advanced(by: sent), raw.count - sent, MSG_NOSIGNAL)
                    : Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw posixError("write browser bridge frame") }
                sent += count
            }
        }
    }

    private static func readExactly(_ fd: Int32, count: Int, cancellation: Cancellation?,
                                    deadline: Date?) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var received = 0
            while received < count {
                try cancellation?.check()
                if cancellation != nil || deadline != nil {
                    let waitMilliseconds: Int32
                    if let deadline {
                        let remaining = deadline.timeIntervalSinceNow
                        guard remaining > 0 else { throw BrowserNativeWireError.timedOut }
                        let bounded = min(50.0, max(1.0, ceil(remaining * 1000)))
                        waitMilliseconds = Int32(bounded)
                    } else {
                        waitMilliseconds = 50
                    }
                    var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let polled = poll(&ready, 1, waitMilliseconds)
                    if polled == 0 {
                        if deadline.map({ $0.timeIntervalSinceNow <= 0 }) == true {
                            throw BrowserNativeWireError.timedOut
                        }
                        continue
                    }
                    if polled < 0 {
                        if errno == EINTR { continue }
                        throw posixError("wait for browser bridge response")
                    }
                }
                let amount = Darwin.read(fd, base.advanced(by: received), count - received)
                if amount < 0 && errno == EINTR { continue }
                if amount < 0 && cancellation != nil && (errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                guard amount > 0 else { throw posixError("read browser bridge frame") }
                received += amount
            }
        }
        return data
    }

    private static func posixError(_ operation: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Could not \(operation): \(String(cString: strerror(errno)).trimmingCharacters(in: .whitespacesAndNewlines))"])
    }
}

enum BrowserNativeResponseChannelError: Error {
    case closed
    case timedOut
    case livenessProbePending
    case responseMismatch
    case tooManyAbandonedRequests
}

/// Owns the read side of one persistent native-messaging bridge stream.
/// A timeout abandons only the request waiter; the reader keeps consuming complete frames and discards a
/// matching late reply, so the next caller never reads bytes left by an earlier request.
final class BrowserNativeResponseChannel {
    private final class Waiter {
        var result: Result<[String: Any], Error>?
    }

    private static let maximumAbandonedRequestIDs = 256
    private let descriptor: Int32
    private let state = NSCondition()
    private let writeLock = NSLock()
    private var waiters: [String: Waiter] = [:]
    private var abandonedRequestIDs: Set<String> = []
    private var livenessProbeRequestID: String?
    private var retired = false
    private var readerStarted = false
    private var failureHandler: ((Error) -> Void)?
    private var readerExitHandler: (() -> Void)?

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    func start(onFailure: @escaping (Error) -> Void, onExit: @escaping () -> Void) -> Bool {
        state.lock()
        guard !retired, !readerStarted else {
            state.unlock()
            return false
        }
        readerStarted = true
        failureHandler = onFailure
        readerExitHandler = onExit
        state.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in readResponses() }
        return true
    }

    var hasOutstandingLivenessProbe: Bool {
        state.lock(); defer { state.unlock() }
        return livenessProbeRequestID != nil
    }

    func sendAndWait(_ object: [String: Any], requestID: String, timeout: TimeInterval,
                     cancellation: Cancellation?, isLivenessProbe: Bool,
                     beforeWrite: (() throws -> Void)? = nil) throws -> [String: Any] {
        writeLock.lock()
        defer { writeLock.unlock() }

        let waiter = Waiter()
        state.lock()
        guard readerStarted, !retired else {
            state.unlock()
            throw BrowserNativeResponseChannelError.closed
        }
        guard waiters[requestID] == nil, !abandonedRequestIDs.contains(requestID) else {
            state.unlock()
            throw BrowserNativeResponseChannelError.responseMismatch
        }
        if isLivenessProbe, livenessProbeRequestID != nil {
            state.unlock()
            throw BrowserNativeResponseChannelError.livenessProbePending
        }
        waiters[requestID] = waiter
        if isLivenessProbe { livenessProbeRequestID = requestID }
        state.unlock()

        do {
            try BrowserNativeWire.send(object, to: descriptor, beforeWrite: {
                try cancellation?.check()
                try beforeWrite?()
            })
        } catch {
            state.lock()
            if waiters[requestID] === waiter { waiters[requestID] = nil }
            if livenessProbeRequestID == requestID { livenessProbeRequestID = nil }
            state.broadcast()
            state.unlock()
            throw error
        }

        let deadline = Date(timeIntervalSinceNow: max(0.001, timeout))
        state.lock()
        while true {
            do {
                try cancellation?.check()
            } catch {
                let overflow = abandonLocked(requestID, waiter: waiter)
                state.unlock()
                if overflow { fail(BrowserNativeResponseChannelError.tooManyAbandonedRequests) }
                throw error
            }

            if let outcome = waiter.result {
                if waiters[requestID] === waiter { waiters[requestID] = nil }
                if livenessProbeRequestID == requestID { livenessProbeRequestID = nil }
                state.unlock()
                return try outcome.get()
            }

            if retired {
                state.unlock()
                throw BrowserNativeResponseChannelError.closed
            }

            let now = Date()
            if now >= deadline {
                let overflow = abandonLocked(requestID, waiter: waiter)
                state.unlock()
                if overflow { fail(BrowserNativeResponseChannelError.tooManyAbandonedRequests) }
                throw BrowserNativeResponseChannelError.timedOut
            }
            _ = state.wait(until: min(deadline, now.addingTimeInterval(0.05)))
        }
    }

    /// Stops waiting and wakes callers. The BrowserPeer owns descriptor shutdown and close ordering.
    func stop() {
        state.lock()
        guard !retired else {
            state.unlock()
            return
        }
        retired = true
        for waiter in waiters.values where waiter.result == nil {
            waiter.result = .failure(BrowserNativeResponseChannelError.closed)
        }
        state.broadcast()
        state.unlock()
    }

    private func abandonLocked(_ requestID: String, waiter: Waiter) -> Bool {
        if waiters[requestID] === waiter { waiters[requestID] = nil }
        if waiter.result != nil {
            if livenessProbeRequestID == requestID { livenessProbeRequestID = nil }
            state.broadcast()
            return false
        }
        guard abandonedRequestIDs.count < Self.maximumAbandonedRequestIDs else { return true }
        abandonedRequestIDs.insert(requestID)
        state.broadcast()
        return false
    }

    private func readResponses() {
        defer { readerExitHandler?() }
        while true {
            state.lock()
            let shouldStop = retired
            state.unlock()
            if shouldStop { return }

            let response: [String: Any]
            do {
                response = try BrowserNativeWire.receive(from: descriptor)
            } catch {
                fail(error)
                return
            }

            guard let requestID = response["request_id"] as? String,
                  !requestID.isEmpty, requestID.count <= 128 else {
                fail(BrowserNativeResponseChannelError.responseMismatch)
                return
            }

            var fatalError: Error?
            state.lock()
            if retired {
                state.unlock()
                return
            }

            if let waiter = waiters[requestID] {
                if waiter.result == nil {
                    waiter.result = .success(response)
                    state.broadcast()
                } else {
                    fatalError = BrowserNativeResponseChannelError.responseMismatch
                }
            } else if abandonedRequestIDs.remove(requestID) != nil {
                if livenessProbeRequestID == requestID { livenessProbeRequestID = nil }
            } else if let (activeRequestID, waiter) = waiters.first {
                waiters[activeRequestID] = nil
                waiter.result = .failure(BrowserNativeResponseChannelError.responseMismatch)
                if livenessProbeRequestID == activeRequestID { livenessProbeRequestID = nil }
                if abandonedRequestIDs.count < Self.maximumAbandonedRequestIDs {
                    abandonedRequestIDs.insert(activeRequestID)
                } else {
                    fatalError = BrowserNativeResponseChannelError.tooManyAbandonedRequests
                }
                state.broadcast()
            } else {
                fatalError = BrowserNativeResponseChannelError.responseMismatch
            }
            state.unlock()

            if let fatalError {
                fail(fatalError)
                return
            }
        }
    }

    private func fail(_ error: Error) {
        let handler: ((Error) -> Void)?
        state.lock()
        guard !retired else {
            state.unlock()
            return
        }
        retired = true
        for waiter in waiters.values where waiter.result == nil {
            waiter.result = .failure(error)
        }
        handler = failureHandler
        state.broadcast()
        state.unlock()
        handler?(error)
    }
}
