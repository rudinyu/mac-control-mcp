import Darwin
import Foundation

// Private per-user socket and length-prefixed JSON frames shared by MacControl and the browser native host.
enum BrowserNativeWire {
    static let maximumMessageBytes = 1_000_000
    static let safariAppGroup = "group.tw.com.eaman.MacControlBrowser"

    static var socketPath: String {
        cachesDirectory.appendingPathComponent("MacControl/BrowserBridge/native.sock").path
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
        try connect(to: socketPath)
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
        try bindAndListen(at: socketPath)
    }

    static func bindAndListen(at path: String) throws -> Int32 {
        try prepareSocketDirectory(for: path)
        var existing = stat()
        if lstat(path, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFSOCK, existing.st_uid == getuid() else {
                throw NSError(domain: "MacControlBrowser", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "A non-owned file blocks the browser bridge socket."])
            }
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            if probe >= 0 {
                var address = try addressForSocket(path)
                let connected = withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                close(probe)
                if connected == 0 {
                    throw NSError(domain: "MacControlBrowser", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "Another MacControl browser bridge is already running."])
                }
            }
            guard unlink(path) == 0 else { throw posixError("remove stale browser socket") }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError("create browser listener") }
        var address = try addressForSocket(path)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            let error = posixError("start browser bridge listener")
            close(fd)
            _ = unlink(path)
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

    static func receive(from fd: Int32) throws -> [String: Any] {
        let header = try readExactly(fd, count: 4)
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        guard length > 0, length <= maximumMessageBytes else {
            throw NSError(domain: "MacControlBrowser", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "Browser bridge frame length is invalid."])
        }
        let body = try readExactly(fd, count: Int(length))
        guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw NSError(domain: "MacControlBrowser", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "Browser bridge frame is not a JSON object."])
        }
        return object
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

    private static var cachesDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ??
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
    }

    private static func writeAll(_ fd: Int32, _ data: Data, beforeWrite: (() throws -> Void)? = nil) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            try beforeWrite?()
            while sent < raw.count {
                let count = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw posixError("write browser bridge frame") }
                sent += count
            }
        }
    }

    private static func readExactly(_ fd: Int32, count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var received = 0
            while received < count {
                let amount = Darwin.read(fd, base.advanced(by: received), count - received)
                if amount < 0 && errno == EINTR { continue }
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
